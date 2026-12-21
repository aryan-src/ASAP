from concurrent.futures import ThreadPoolExecutor
import time
import hashlib
import io
from pathlib import Path
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from backend import auth, db, fcm_service
from backend import main as backend_main
from backend.main import app


def _create_user(
    user_id: str,
    role: str,
    password: str,
    campus_id: str | None = db.MOCK_CAMPUS_ID,
    real_pin: str | None = None,
    duress_pin: str | None = None,
):
    resolved_campus = None if role == "admin" else campus_id
    return db.upsert_user(
        campus_reg_id=user_id,
        full_name=f"User {user_id}",
        role=role,
        campus_id=resolved_campus,
        password_hash=auth.hash_secret(password),
        real_pin_hash=auth.hash_secret(real_pin) if real_pin else None,
        duress_pin_hash=auth.hash_secret(duress_pin) if duress_pin else None,
    )


def _headers(client: TestClient, user_id: str, password: str) -> dict[str, str]:
    resp = client.post(
        "/api/v1/auth/login",
        json={"user_id": user_id, "password": password},
    )
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


@pytest.fixture(autouse=True)
def clean_lifecycle_state(monkeypatch):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "1")
    db.clear_local_mock_stores()
    db.seed_mock_defaults()
    auth.login_rate_limiter.reset()
    auth.pin_rate_limiter.reset()
    yield
    db.clear_local_mock_stores()
    auth.login_rate_limiter.reset()
    auth.pin_rate_limiter.reset()


client = TestClient(app)


def _seed_campus_users():
    db.upsert_campus(
        {
            "id": "campus_b",
            "name": "Campus B",
            "center_lat": 20.0,
            "center_lon": 20.0,
            "radius_m": 500.0,
            "min_radius_m": 0.0,
            "is_active": True,
        }
    )
    _create_user(
        "STU_1",
        "student",
        "stu-1-pass!",
        real_pin="4821",
        duress_pin="7395",
    )
    _create_user("GRD_01", "guard", "grd-01-pass!")
    _create_user("GRD_02", "guard", "grd-02-pass!")
    _create_user("GRD_OTHER", "guard", "grd-other-pass!", campus_id="campus_b")
    _create_user("ADM_01", "admin", "adm-01-pass!")


def test_migration_005_and_schema_lifecycle_grants_and_events():
    mig = Path("backend/migrations/005_lifecycle.sql").read_text(encoding="utf-8")
    schema = Path("backend/schema.sql").read_text(encoding="utf-8")

    assert "BEGIN;" in mig and "COMMIT;" in mig
    assert "CREATE TABLE IF NOT EXISTS incident_events" in mig
    assert "GRANT USAGE ON SCHEMA public TO service_role;" in mig
    assert "GRANT ALL ON TABLE incident_events TO service_role;" in mig
    assert "GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO service_role;" in mig
    assert "GRANT USAGE, ALL" not in mig
    assert "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO service_role;" in mig
    assert "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;" in mig
    assert "NOTIFY pgrst, 'reload schema';" in mig
    assert "ENABLE ROW LEVEL SECURITY" in mig and "DISABLE ROW LEVEL SECURITY" in mig
    assert "lifecycle_state TEXT NOT NULL DEFAULT 'triggered'" in schema
    assert "CREATE TABLE IF NOT EXISTS incident_events" in schema


def test_full_lifecycle_handoff_to_another_campus_guard_and_event_log(monkeypatch):
    _seed_campus_users()
    pushes = []

    monkeypatch.setattr(
        fcm_service,
        "send_emergency_push",
        lambda tokens, inc: pushes.append(("ASAP_SOS", list(tokens), inc)) or len(tokens),
    )
    monkeypatch.setattr(
        fcm_service,
        "send_incident_update_push",
        lambda tokens, **kw: pushes.append(("ASAP_INCIDENT_UPDATE", list(tokens), kw))
        or len(tokens),
    )
    monkeypatch.setattr(
        fcm_service,
        "send_sos_cancelled_push",
        lambda tokens, **kw: pushes.append(("ASAP_SOS_CANCELLED", list(tokens), kw))
        or len(tokens),
    )

    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    grd2_hdr = _headers(client, "GRD_02", "grd-02-pass!")

    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": "tok_grd_01"},
            headers=grd1_hdr,
        ).status_code
        == 200
    )
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": "tok_grd_02"},
            headers=grd2_hdr,
        ).status_code
        == 200
    )

    trig = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0, "battery_level": 80},
        headers=stu_hdr,
    )
    assert trig.status_code == 201
    trig_json = trig.json()
    inc_id = trig_json["incident_id"]
    # Student trigger response must never expose guard lifecycle fields
    assert "lifecycle_state" not in trig_json
    assert "acknowledged_by" not in trig_json

    active_0 = client.get("/api/v1/sos/active", headers=grd2_hdr).json()
    assert len(active_0) == 1
    assert active_0[0]["lifecycle_state"] == "triggered"
    assert active_0[0]["acknowledged_by"] is None

    # GRD_01 acknowledges
    ack = client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=grd1_hdr)
    assert ack.status_code == 200
    ack_data = ack.json()
    assert ack_data["lifecycle_state"] == "acknowledged"
    assert ack_data["actor_id"] == "GRD_01"
    assert ack_data["is_original_handler"] is True
    assert ack_data["acknowledged_by"] == "GRD_01"
    assert ack_data["acknowledged_at"] is not None

    # Decision 1: GRD_02 (same campus) CAN advance en-route and resolve, recording actor_id and is_original_handler=False
    enroute = client.post(f"/api/v1/sos/{inc_id}/en-route", headers=grd2_hdr)
    assert enroute.status_code == 200
    enr_data = enroute.json()
    assert enr_data["lifecycle_state"] == "responding"
    assert enr_data["actor_id"] == "GRD_02"
    assert enr_data["is_original_handler"] is False
    assert enr_data["acknowledged_by"] == "GRD_01"
    assert enr_data["responding_by"] == "GRD_02"
    assert enr_data["responding_at"] is not None

    active_mid = client.get("/api/v1/sos/active", headers=grd1_hdr).json()
    assert len(active_mid) == 1
    assert active_mid[0]["lifecycle_state"] == "responding"
    assert active_mid[0]["acknowledged_by"] == "GRD_01"
    assert active_mid[0]["responding_by"] == "GRD_02"

    # Guards can NEVER resolve directly (403); must use /resolve-request
    direct_resolve = client.post(
        f"/api/v1/sos/{inc_id}/resolve",
        json={"outcome": "referred_112", "note": "Escorted to ambulance"},
        headers=grd2_hdr,
    )
    assert direct_resolve.status_code == 403

    # GRD_02 requests student confirmation with outcome and note -> stays ACTIVE & audio continues
    req_resolve = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request",
        json={"outcome": "referred_112", "note": "Escorted to ambulance"},
        headers=grd2_hdr,
    )
    assert req_resolve.status_code == 200
    req_data = req_resolve.json()
    assert req_data["status"] == "ACTIVE"
    assert req_data["lifecycle_state"] == "responding"
    assert req_data["resolve_request_status"] == "pending"
    assert req_data["resolve_requested_by"] == "GRD_02"
    assert req_data["resolve_requested_outcome"] == "referred_112"
    assert req_data["resolve_requested_note"] == "Escorted to ambulance"

    # Active feed still includes incident & student still can upload audio and see pending request (no guard leak)
    active_pending = client.get("/api/v1/sos/active", headers=grd1_hdr).json()
    assert len(active_pending) == 1
    assert active_pending[0]["status"] == "ACTIVE"
    assert active_pending[0]["resolve_request_status"] == "pending"

    audio_bytes = b"STILL_RECORDING_WHILE_PENDING"
    audio_resp = client.post(
        f"/api/v1/sos/{inc_id}/audio",
        files={"file": ("c1.m4a", io.BytesIO(audio_bytes), "audio/mp4")},
        data={
            "chunk_index": 1,
            "sha256_hash": hashlib.sha256(audio_bytes).hexdigest(),
            "recorded_at": "2026-12-20T12:00:00Z",
        },
        headers=stu_hdr,
    )
    assert audio_resp.status_code == 200
    assert audio_resp.json()["incident_closed"] is False

    my_active = client.get(
        f"/api/v1/sos/my-active?incident_id={inc_id}",
        headers=stu_hdr,
    )
    assert my_active.status_code == 200
    my_json = my_active.json()
    assert my_json["has_active_incident"] is True
    assert my_json["explicitly_closed"] is False
    assert my_json["resolve_request"]["status"] == "pending"
    assert "resolve_requested_by" not in my_json
    assert my_json["lifecycle_state"] == "responding"
    assert my_json["acknowledged_at"] is not None
    assert my_json["responding_at"] is not None
    assert "acknowledged_by" not in my_json
    assert "responding_by" not in my_json

    # Student confirms with Real PIN -> closes incident
    confirm = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request/respond",
        json={"decision": "confirm", "pin": "4821"},
        headers=stu_hdr,
    )
    assert confirm.status_code == 200
    assert confirm.json() == {
        "decision": "confirm",
        "action": "STOP_ALL",
        "status": "RESOLVED",
        "incident_id": inc_id,
    }

    # Active feed drops confirmed incident & my-active gives explicit closure signal
    assert client.get("/api/v1/sos/active", headers=grd1_hdr).json() == []
    my_after = client.get(
        f"/api/v1/sos/my-active?incident_id={inc_id}",
        headers=stu_hdr,
    ).json()
    assert my_after["has_active_incident"] is False
    assert my_after["explicitly_closed"] is True
    assert my_after["closed_incident_id"] == inc_id

    # Append-only incident_events captured every actor and transition in order
    events = db.get_incident_events(inc_id)
    assert [
        (e["event_type"], e["actor_id"], e["actor_role"]) for e in events
    ] == [
        ("triggered", "STU_1", "student"),
        ("acknowledged", "GRD_01", "guard"),
        ("responding", "GRD_02", "guard"),
        ("resolve_requested", "GRD_02", "guard"),
        ("resolve_request_confirmed", "STU_1", "student"),
    ]
    assert events[2]["metadata"]["is_original_handler"] is False
    assert events[3]["metadata"]["outcome"] == "referred_112"
    assert events[3]["metadata"]["note"] == "Escorted to ambulance"
    assert events[4]["metadata"]["requested_by"] == "GRD_02"

    update_pushes = [p for p in pushes if p[0] == "ASAP_INCIDENT_UPDATE"]
    assert [p[2]["lifecycle_state"] for p in update_pushes] == [
        "acknowledged",
        "responding",
        "responding",
    ]
    cancel_pushes = [p for p in pushes if p[0] == "ASAP_SOS_CANCELLED"]
    assert len(cancel_pushes) == 1
    assert set(cancel_pushes[0][1]) == {"tok_grd_01", "tok_grd_02"}
    for _, _, kw in update_pushes + cancel_pushes:
        assert "latitude" not in kw and "longitude" not in kw


def test_transition_validation_401_403_404_and_no_skipping_or_backwards():
    _seed_campus_users()
    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    other_grd_hdr = _headers(client, "GRD_OTHER", "grd-other-pass!")
    adm_hdr = _headers(client, "ADM_01", "adm-01-pass!")

    inc_id = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]

    # 401 unauthenticated
    assert client.post(f"/api/v1/sos/{inc_id}/acknowledge").status_code == 401
    assert client.post(f"/api/v1/sos/{inc_id}/en-route").status_code == 401
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/resolve-request",
            json={"outcome": "handled"},
        ).status_code
        == 401
    )
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/admin-close",
            json={"reason": "Closed after audit"},
        ).status_code
        == 401
    )

    # 403 student & other-campus guard; admin-close is strictly admin-only
    for bad_hdr in (stu_hdr, other_grd_hdr):
        assert client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=bad_hdr).status_code == 403
        assert client.post(f"/api/v1/sos/{inc_id}/en-route", headers=bad_hdr).status_code == 403
        assert (
            client.post(
                f"/api/v1/sos/{inc_id}/resolve-request",
                json={"outcome": "handled"},
                headers=bad_hdr,
            ).status_code
            == 403
        )
        assert (
            client.post(
                f"/api/v1/sos/{inc_id}/admin-close",
                json={"reason": "Guard attempting close"},
                headers=bad_hdr,
            ).status_code
            == 403
        )
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/admin-close",
            json={"reason": "Same campus guard blocked"},
            headers=grd1_hdr,
        ).status_code
        == 403
    )
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/resolve",
            json={"outcome": "handled"},
            headers=grd1_hdr,
        ).status_code
        == 403
    )

    # 404 missing incident
    assert client.post("/api/v1/sos/INC_MISSING/acknowledge", headers=grd1_hdr).status_code == 404

    # Cannot skip triggered -> en-route or triggered -> resolve-request
    skip_enr = client.post(f"/api/v1/sos/{inc_id}/en-route", headers=grd1_hdr)
    assert skip_enr.status_code == 409
    assert skip_enr.json()["conflict_reason"] == "not_acknowledged"

    skip_res = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request",
        json={"outcome": "handled"},
        headers=grd1_hdr,
    )
    assert skip_res.status_code == 409
    assert skip_res.json()["conflict_reason"] == "not_acknowledged"

    # Admin can advance any campus, still obeying strict sequence
    assert client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=adm_hdr).status_code == 200
    assert client.post(f"/api/v1/sos/{inc_id}/en-route", headers=adm_hdr).status_code == 200

    # No backwards / duplicate transitions from responding
    dup_ack = client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=grd1_hdr)
    assert dup_ack.status_code == 409
    assert dup_ack.json()["conflict_reason"] == "already_acknowledged"
    assert dup_ack.json()["acknowledged_by"] == "ADM_01"

    dup_enr = client.post(f"/api/v1/sos/{inc_id}/en-route", headers=grd1_hdr)
    assert dup_enr.status_code == 409
    assert dup_enr.json()["conflict_reason"] == "already_responding"

    # Student-only outcome cannot be spoofed in resolve-request
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/resolve-request",
            json={"outcome": "student_cancelled"},
            headers=grd1_hdr,
        ).status_code
        == 422
    )

    # Admin close requires non-empty reason >= 3 chars
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/admin-close",
            json={"reason": "   "},
            headers=adm_hdr,
        ).status_code
        == 422
    )

    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/admin-close",
            json={"reason": "Verified false alarm by CCTV", "outcome": "false_alarm"},
            headers=adm_hdr,
        ).status_code
        == 200
    )

    # No transition allowed after admin close
    for path, body in (
        ("acknowledge", None),
        ("en-route", None),
        ("resolve-request", {"outcome": "handled"}),
        ("admin-close", {"reason": "Duplicate close"}),
    ):
        resp = client.post(f"/api/v1/sos/{inc_id}/{path}", json=body, headers=adm_hdr if path == "admin-close" else grd1_hdr)
        assert resp.status_code == 409
        assert resp.json()["conflict_reason"] == "already_resolved"


def test_concurrent_acknowledge_first_guard_wins_with_409():
    _seed_campus_users()
    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    grd2_hdr = _headers(client, "GRD_02", "grd-02-pass!")

    inc_id = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]

    def _ack(hdr):
        return client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=hdr)

    with ThreadPoolExecutor(max_workers=2) as pool:
        f1 = pool.submit(_ack, grd1_hdr)
        f2 = pool.submit(_ack, grd2_hdr)
        r1 = f1.result()
        r2 = f2.result()

    statuses = sorted([r1.status_code, r2.status_code])
    assert statuses == [200, 409]
    winner = r1 if r1.status_code == 200 else r2
    loser = r2 if r1.status_code == 200 else r1

    winner_id = winner.json()["acknowledged_by"]
    assert winner_id in ("GRD_01", "GRD_02")
    assert loser.json()["conflict_reason"] == "already_acknowledged"
    assert loser.json()["acknowledged_by"] == winner_id
    assert f"Already acknowledged by {winner_id}" in loser.json()["detail"]


def test_student_cancel_vs_acknowledge_race_and_duress_non_leak(monkeypatch):
    _seed_campus_users()
    sent_pushes = []

    monkeypatch.setattr(
        fcm_service.firebase_admin,
        "_apps",
        {"default": SimpleNamespace()},
    )
    monkeypatch.setattr(fcm_service, "get_fcm_app", lambda: SimpleNamespace())

    class _FakeMessage:
        def __init__(self, **kwargs):
            self.data = kwargs.get("data", {})
            self.fids = kwargs.get("fids")
            self.tokens = kwargs.get("tokens")

    monkeypatch.setattr(fcm_service.messaging, "MulticastMessage", _FakeMessage)
    monkeypatch.setattr(
        fcm_service.messaging,
        "send_each_for_multicast",
        lambda msg, app=None: sent_pushes.append(msg.data)
        or SimpleNamespace(success_count=1, failure_count=0, responses=[]),
    )

    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": "fid_guard_01"},
            headers=grd1_hdr,
        ).status_code
        == 200
    )

    # 1. Student real-PIN cancel beats guard acknowledge -> guard gets 409 student_cancelled
    inc_cancel_first = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]

    cancel_resp = client.post(
        f"/api/v1/sos/{inc_cancel_first}/cancel",
        json={"pin": "4821"},
        headers=stu_hdr,
    )
    assert cancel_resp.status_code == 200
    assert cancel_resp.json() == {"action": "STOP_ALL", "status": "RESOLVED"}

    ack_after_cancel = client.post(
        f"/api/v1/sos/{inc_cancel_first}/acknowledge",
        headers=grd1_hdr,
    )
    assert ack_after_cancel.status_code == 409
    assert ack_after_cancel.json()["conflict_reason"] == "student_cancelled"
    assert ack_after_cancel.json()["detail"] == "Cancelled by student"

    # Second cancel is idempotent with no duplicate cancel push
    assert (
        client.post(
            f"/api/v1/sos/{inc_cancel_first}/cancel",
            json={"pin": "4821"},
            headers=stu_hdr,
        ).status_code
        == 200
    )
    cancel_pushes = [p for p in sent_pushes if p.get("type") == "ASAP_SOS_CANCELLED"]
    assert len(cancel_pushes) == 1
    assert cancel_pushes[0]["incident_id"] == inc_cancel_first
    assert cancel_pushes[0]["resolved_outcome"] == "student_cancelled"
    assert "latitude" not in cancel_pushes[0] and "longitude" not in cancel_pushes[0]

    # 2. Duress PIN entered AFTER guard acknowledged -> changes NOTHING for guard & leaks NOTHING to student
    sent_pushes.clear()
    inc_duress = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]

    assert (
        client.post(f"/api/v1/sos/{inc_duress}/acknowledge", headers=grd1_hdr).status_code
        == 200
    )
    duress_resp = client.post(
        f"/api/v1/sos/{inc_duress}/cancel",
        json={"pin": "7395"},
        headers=stu_hdr,
    )
    assert duress_resp.status_code == 200
    assert duress_resp.json() == {
        "action": "FAKE_CANCEL_CONTINUE_SILENTLY",
        "status": "ACTIVE",
    }

    # Check audio upload response also does not leak guard state
    audio_bytes = b"M4A_BYTES"
    sha = hashlib.sha256(audio_bytes).hexdigest()
    audio_resp = client.post(
        f"/api/v1/sos/{inc_duress}/audio",
        files={"file": ("clip.m4a", io.BytesIO(audio_bytes), "audio/mp4")},
        data={"chunk_index": 1, "sha256_hash": sha, "recorded_at": "2026-12-20T12:00:00Z"},
        headers=stu_hdr,
    )
    assert audio_resp.status_code == 200
    assert "lifecycle_state" not in audio_resp.json()
    assert "acknowledged_by" not in audio_resp.json()

    # Active feed still shows acknowledged state & GRD_01 ownership + is_duress=True
    active_items = client.get("/api/v1/sos/active", headers=grd1_hdr).json()
    assert len(active_items) == 1
    assert active_items[0]["incident_id"] == inc_duress
    assert active_items[0]["lifecycle_state"] == "acknowledged"
    assert active_items[0]["acknowledged_by"] == "GRD_01"
    assert active_items[0]["is_duress"] is True

    # Duress cancel NEVER sends ASAP_SOS_CANCELLED push
    assert [p for p in sent_pushes if p.get("type") == "ASAP_SOS_CANCELLED"] == []

    # 3. Duress incidents can NEVER be closed by student Real PIN (only admin can close).
    real_cancel_on_duress = client.post(
        f"/api/v1/sos/{inc_duress}/cancel",
        json={"pin": "4821"},
        headers=stu_hdr,
    )
    assert real_cancel_on_duress.status_code == 200
    assert real_cancel_on_duress.json() == {
        "action": "FAKE_CANCEL_CONTINUE_SILENTLY",
        "status": "ACTIVE",
    }
    # Remains DURESS_ACTIVE for guards and emits zero ASAP_SOS_CANCELLED push
    assert len(client.get("/api/v1/sos/active", headers=grd1_hdr).json()) == 1
    assert [p for p in sent_pushes if p.get("type") == "ASAP_SOS_CANCELLED"] == []

    # Guard cannot request resolve on a duress incident (409)
    duress_req_resolve = client.post(
        f"/api/v1/sos/{inc_duress}/resolve-request",
        json={"outcome": "handled"},
        headers=grd1_hdr,
    )
    assert duress_req_resolve.status_code == 409
    assert duress_req_resolve.json()["conflict_reason"] == "duress_active"

    # Admin closes duress incident with required reason
    adm_hdr = _headers(client, "ADM_01", "adm-01-pass!")
    adm_close = client.post(
        f"/api/v1/sos/{inc_duress}/admin-close",
        json={"reason": "Student rescued at library; covert duress verified"},
        headers=adm_hdr,
    )
    assert adm_close.status_code == 200
    assert client.get("/api/v1/sos/active", headers=grd1_hdr).json() == []
    assert [p["incident_id"] for p in sent_pushes if p.get("type") == "ASAP_SOS_CANCELLED"] == [
        inc_duress
    ]

    # 4. Separate non-duress incident cancelled by student Real PIN still stops for everyone
    sent_pushes.clear()
    inc_non_duress = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]
    assert client.post(f"/api/v1/sos/{inc_non_duress}/acknowledge", headers=grd1_hdr).status_code == 200
    assert (
        client.post(
            f"/api/v1/sos/{inc_non_duress}/cancel",
            json={"pin": "4821"},
            headers=stu_hdr,
        ).status_code
        == 200
    )
    assert client.get("/api/v1/sos/active", headers=grd1_hdr).json() == []
    assert [p["incident_id"] for p in sent_pushes if p.get("type") == "ASAP_SOS_CANCELLED"] == [
        inc_non_duress
    ]

    # Verify zero pushes anywhere ever carry raw coordinates
    for payload in sent_pushes:
        assert "latitude" not in payload
        assert "longitude" not in payload


def test_resolve_request_reject_and_timeout_restart_survival_and_real_pin_after_timeout(monkeypatch):
    _seed_campus_users()
    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    grd2_hdr = _headers(client, "GRD_02", "grd-02-pass!")
    adm_hdr = _headers(client, "ADM_01", "adm-01-pass!")

    db.upsert_user_fcm_token("GRD_01", "tok_grd_01")
    db.upsert_user_fcm_token("GRD_02", "tok_grd_02")

    sent_pushes = []
    monkeypatch.setattr(
        fcm_service,
        "_send_multicast_data",
        lambda tokens, data, **_kw: sent_pushes.append((list(tokens), dict(data))) or len(tokens),
    )

    # A. Reject path ("I still need help")
    inc_rej = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]
    assert client.post(f"/api/v1/sos/{inc_rej}/acknowledge", headers=grd1_hdr).status_code == 200
    assert (
        client.post(
            f"/api/v1/sos/{inc_rej}/resolve-request",
            json={"outcome": "handled", "note": "Check-in requested"},
            headers=grd1_hdr,
        ).status_code
        == 200
    )

    sent_pushes.clear()
    rej_resp = client.post(
        f"/api/v1/sos/{inc_rej}/resolve-request/respond",
        json={"decision": "reject"},
        headers=stu_hdr,
    )
    assert rej_resp.status_code == 200
    assert rej_resp.json()["action"] == "REJECTED"

    # Stays ACTIVE, flagged needs_admin_review, only GRD_02 alerted (requester GRD_01 excluded!)
    active_list = client.get("/api/v1/sos/active", headers=grd2_hdr).json()
    assert len(active_list) == 1
    assert active_list[0]["status"] == "ACTIVE"
    assert active_list[0]["needs_admin_review"] is True
    assert active_list[0]["needs_admin_review_reason"] == "rejected_by_student"
    review_pushes = [p for p in sent_pushes if p[1].get("type") == "ASAP_NEEDS_ADMIN_REVIEW"]
    assert len(review_pushes) == 1
    assert review_pushes[0][0] == ["tok_grd_02"]
    assert review_pushes[0][1]["excluded_guard_id"] == "GRD_01"

    # Cannot request resolve again once needs_admin_review is True
    re_req = client.post(
        f"/api/v1/sos/{inc_rej}/resolve-request",
        json={"outcome": "handled"},
        headers=grd2_hdr,
    )
    assert re_req.status_code == 409
    assert re_req.json()["conflict_reason"] == "needs_admin_review"

    assert (
        client.post(
            f"/api/v1/sos/{inc_rej}/admin-close",
            json={"reason": "Security patrol resolved on scene"},
            headers=adm_hdr,
        ).status_code
        == 200
    )

    # B. Configurable timeout surviving restart (lifespan boot sweep) + Real PIN accepted after timeout
    monkeypatch.setenv("RESOLVE_CONFIRM_TIMEOUT_SECONDS", "1")
    inc_to = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]
    assert client.post(f"/api/v1/sos/{inc_to}/acknowledge", headers=grd1_hdr).status_code == 200
    assert (
        client.post(
            f"/api/v1/sos/{inc_to}/resolve-request",
            json={"outcome": "false_alarm"},
            headers=grd1_hdr,
        ).status_code
        == 200
    )
    time.sleep(1.15)
    sent_pushes.clear()

    # Simulated backend restart runs lifespan startup sweep immediately
    with TestClient(app) as booted_client:
        active_after_boot = booted_client.get("/api/v1/sos/active", headers=grd2_hdr).json()
        assert len(active_after_boot) == 1
        assert active_after_boot[0]["status"] == "ACTIVE"
        assert active_after_boot[0]["resolve_request_status"] == "timed_out"
        assert active_after_boot[0]["needs_admin_review"] is True
        assert active_after_boot[0]["needs_admin_review_reason"] == "timeout"

    timeout_pushes = [p for p in sent_pushes if p[1].get("type") == "ASAP_NEEDS_ADMIN_REVIEW"]
    assert len(timeout_pushes) == 1
    assert timeout_pushes[0][0] == ["tok_grd_02"]
    assert timeout_pushes[0][1]["reason"] == "timeout"
    assert ("resolve_request_timed_out", "SYSTEM", "system") in [
        (e["event_type"], e["actor_id"], e["actor_role"]) for e in db.get_incident_events(inc_to)
    ]

    # Change 2: Valid Real PIN still closes a non-duress incident after timeout
    confirm_after_to = client.post(
        f"/api/v1/sos/{inc_to}/resolve-request/respond",
        json={"decision": "confirm", "pin": "4821"},
        headers=stu_hdr,
    )
    assert confirm_after_to.status_code == 200
    assert confirm_after_to.json()["action"] == "STOP_ALL"
    assert confirm_after_to.json()["status"] == "RESOLVED"
    assert client.get("/api/v1/sos/active", headers=adm_hdr).json() == []


def test_duress_at_confirm_masks_requester_everywhere_and_accepts_after_timeout_or_offline(monkeypatch):
    _seed_campus_users()
    # Login student so offline PIN bundle is generated on login
    login_res = client.post(
        "/api/v1/auth/login",
        json={"user_id": "STU_1", "password": "stu-1-pass!"},
    )
    assert login_res.status_code == 200
    stu_hdr = {"Authorization": f"Bearer {login_res.json()['access_token']}"}
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    grd2_hdr = _headers(client, "GRD_02", "grd-02-pass!")
    adm_hdr = _headers(client, "ADM_01", "adm-01-pass!")

    db.upsert_user_fcm_token("GRD_01", "tok_grd_01")
    db.upsert_user_fcm_token("GRD_02", "tok_grd_02")

    sent_pushes = []
    monkeypatch.setattr(
        fcm_service,
        "_send_multicast_data",
        lambda tokens, data, **_kw: sent_pushes.append((list(tokens), dict(data))) or len(tokens),
    )

    inc_id = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]

    # Upload chunk 1 BEFORE confirm
    c1 = b"PRE_CONFIRM_AUDIO"
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/audio",
            files={"file": ("c1.m4a", io.BytesIO(c1), "audio/mp4")},
            data={
                "chunk_index": 1,
                "sha256_hash": hashlib.sha256(c1).hexdigest(),
                "recorded_at": "2026-12-20T12:00:00Z",
            },
            headers=stu_hdr,
        ).status_code
        == 200
    )

    assert client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=grd1_hdr).status_code == 200
    assert client.post(f"/api/v1/sos/{inc_id}/en-route", headers=grd1_hdr).status_code == 200
    monkeypatch.setenv("RESOLVE_CONFIRM_TIMEOUT_SECONDS", "1")
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/resolve-request",
            json={"outcome": "handled", "note": "Coerced confirm test"},
            headers=grd1_hdr,
        ).status_code
        == 200
    )

    # Wait past timeout so we verify Change 2 (duress accepted even after timeout) AND Change 1 (requester mask)!
    time.sleep(1.15)
    sent_pushes.clear()

    duress_confirm = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request/respond",
        json={"decision": "confirm", "pin": "7395"},
        headers=stu_hdr,
    )
    assert duress_confirm.status_code == 200
    assert duress_confirm.json() == {
        "decision": "confirm",
        "action": "FAKE_CANCEL_CONTINUE_SILENTLY",
        "status": "ACTIVE",
        "incident_id": inc_id,
    }

    # Change 1 pushes: requester GRD_01 got ONLY ASAP_SOS_CANCELLED; GRD_02 got ASAP_DURESS_ALERT
    cancel_pushes = [p for p in sent_pushes if p[1].get("type") == "ASAP_SOS_CANCELLED"]
    duress_pushes = [p for p in sent_pushes if p[1].get("type") == "ASAP_DURESS_ALERT"]
    assert len(cancel_pushes) == 1 and cancel_pushes[0][0] == ["tok_grd_01"]
    assert len(duress_pushes) == 1 and duress_pushes[0][0] == ["tok_grd_02"]
    assert duress_pushes[0][1]["excluded_guard_id"] == "GRD_01"

    # Change 1 polling/lists: GRD_01 sees []; GRD_02 & ADM_01 see DURESS_ACTIVE
    assert client.get("/api/v1/sos/active", headers=grd1_hdr).json() == []
    for viewer_hdr in (grd2_hdr, adm_hdr):
        rows = client.get("/api/v1/sos/active", headers=viewer_hdr).json()
        assert len(rows) == 1
        assert rows[0]["incident_id"] == inc_id
        assert rows[0]["status"] == "DURESS_ACTIVE"
        assert rows[0]["is_duress"] is True

    # Change 1 direct API responses: GRD_01 sees exact normal resolved conflict
    for ep, body in (
        ("acknowledge", None),
        ("en-route", None),
        ("resolve-request", {"outcome": "handled"}),
    ):
        resp = client.post(f"/api/v1/sos/{inc_id}/{ep}", json=body, headers=grd1_hdr)
        assert resp.status_code == 409
        assert resp.json()["conflict_reason"] == "already_resolved"
        assert resp.json()["lifecycle_state"] == "resolved"
        assert resp.json()["resolved_outcome"] == "handled"
        assert resp.json()["resolved_by"] == "STU_1"

    # Upload covert post-duress audio chunk AFTER duress confirm
    c2 = b"POST_DURESS_COVERT_AUDIO"
    post_ts = "2099-01-01T00:00:00Z"
    aud2 = client.post(
        f"/api/v1/sos/{inc_id}/audio",
        files={"file": ("c2.m4a", io.BytesIO(c2), "audio/mp4")},
        data={
            "chunk_index": 2,
            "sha256_hash": hashlib.sha256(c2).hexdigest(),
            "recorded_at": post_ts,
        },
        headers=stu_hdr,
    )
    assert aud2.status_code == 200
    assert aud2.json()["incident_closed"] is False

    # Requester GRD_01 only sees chunk 1; GRD_02 & ADM_01 see both chunk 1 and chunk 2
    assert [c["chunk_index"] for c in client.get(f"/api/v1/sos/{inc_id}/audio", headers=grd1_hdr).json()] == [1]
    assert [c["chunk_index"] for c in client.get(f"/api/v1/sos/{inc_id}/audio", headers=grd2_hdr).json()] == [1, 2]
    assert [c["chunk_index"] for c in client.get(f"/api/v1/sos/{inc_id}/audio", headers=adm_hdr).json()] == [1, 2]

    # Change 3: student my-active hides duress and does NOT set explicitly_closed=True
    my_duress = client.get(f"/api/v1/sos/my-active?incident_id={inc_id}", headers=stu_hdr).json()
    assert my_duress["has_active_incident"] is False
    assert my_duress["explicitly_closed"] is False

    # Late offline sync of offline_proof (duress) is still accepted even though incident is already DURESS_ACTIVE
    import base64, hmac, json as _json

    user_rec = db.get_user_by_reg_id("STU_1")
    assert user_rec is not None and user_rec.get("offline_pin_bundle")
    bundle = _json.loads(user_rec["offline_pin_bundle"])
    cap_nonce = bundle["cap_nonce"]
    cap_secret = hmac.new(
        auth.get_jwt_secret().encode("utf-8"),
        f"asap:offline_cap:duress:STU_1:{cap_nonce}".encode("utf-8"),
        hashlib.sha256,
    ).digest()
    nonce = "nonce123456"
    issued_at = "2026-12-21T00:00:00Z"
    proof_sig = hmac.new(
        cap_secret,
        f"STU_1|{inc_id}|FAKE_CANCEL_CONTINUE_SILENTLY|{nonce}|{issued_at}".encode("utf-8"),
        hashlib.sha256,
    ).hexdigest()
    late_offline_resp = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request/respond",
        json={
            "decision": "confirm",
            "offline_proof": {
                "target_id": inc_id,
                "action": "FAKE_CANCEL_CONTINUE_SILENTLY",
                "nonce": nonce,
                "issued_at": issued_at,
                "signature": proof_sig,
            },
        },
        headers=stu_hdr,
    )
    assert late_offline_resp.status_code == 200
    assert late_offline_resp.json()["action"] == "FAKE_CANCEL_CONTINUE_SILENTLY"

    # Finally admin closes duress incident -> audio upload & my-active expose explicit close signal
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/admin-close",
            json={"reason": "Student safe with campus security supervisor"},
            headers=adm_hdr,
        ).status_code
        == 200
    )
    c3 = b"FINAL_BUFFER_AFTER_CLOSE"
    aud3 = client.post(
        f"/api/v1/sos/{inc_id}/audio",
        files={"file": ("c3.m4a", io.BytesIO(c3), "audio/mp4")},
        data={
            "chunk_index": 3,
            "sha256_hash": hashlib.sha256(c3).hexdigest(),
            "recorded_at": "2099-01-01T00:01:00Z",
        },
        headers=stu_hdr,
    )
    assert aud3.status_code == 200
    assert aud3.json()["incident_closed"] is True
    my_closed = client.get(f"/api/v1/sos/my-active?incident_id={inc_id}", headers=stu_hdr).json()
    assert my_closed["explicitly_closed"] is True
    assert my_closed["closed_incident_id"] == inc_id


def test_evidence_immutability_and_migration_007_constraints():
    _seed_campus_users()
    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")

    inc_id = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]

    clip = b"ORIGINAL_CHUNK"
    clip_sha = hashlib.sha256(clip).hexdigest()
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/audio",
            files={"file": ("c1.m4a", io.BytesIO(clip), "audio/mp4")},
            data={"chunk_index": 1, "sha256_hash": clip_sha, "recorded_at": "2026-12-20T12:00:00Z"},
            headers=stu_hdr,
        ).status_code
        == 200
    )

    # Idempotent retry with exact hash succeeds
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/audio",
            files={"file": ("c1.m4a", io.BytesIO(clip), "audio/mp4")},
            data={"chunk_index": 1, "sha256_hash": clip_sha, "recorded_at": "2026-12-20T12:00:00Z"},
            headers=stu_hdr,
        ).status_code
        == 200
    )

    # Overwriting chunk index 1 with different bytes/hash fails 409 Conflict
    tampered = b"OVERWRITTEN_CHUNK"
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/audio",
            files={"file": ("c1.m4a", io.BytesIO(tampered), "audio/mp4")},
            data={
                "chunk_index": 1,
                "sha256_hash": hashlib.sha256(tampered).hexdigest(),
                "recorded_at": "2026-12-20T12:00:05Z",
            },
            headers=stu_hdr,
        ).status_code
        == 409
    )

    # Direct DELETE calls on incident / audio / events are not allowed (405)
    assert client.delete(f"/api/v1/sos/{inc_id}/audio", headers=grd1_hdr).status_code == 405
    assert client.delete(f"/api/v1/sos/{inc_id}/resolve", headers=grd1_hdr).status_code == 405

    # Verify migration 007 and schema.sql parity (cleanup-safe triggers, grants, constraints)
    repo_root = Path(__file__).resolve().parents[2]
    mig_007 = (repo_root / "backend" / "migrations" / "007_guarded_resolve.sql").read_text()
    schema_sql = (repo_root / "backend" / "schema.sql").read_text()
    for sql in (mig_007, schema_sql):
        assert "prevent_evidence_mutation" in sql
        assert "asap.allow_cleanup" in sql
        assert "NOT EXISTS" in sql
        assert "'system'" in sql
        assert "'admin_closed'" in sql
        assert "trg_incident_events_immutable" in sql
        assert "trg_audio_evidence_immutable" in sql
    assert "GRANT USAGE ON SCHEMA public TO service_role;" in mig_007
    assert "NOTIFY pgrst, 'reload schema';" in mig_007


def test_student_push_for_resolve_request_duress_and_admin_close(monkeypatch):
    _seed_campus_users()
    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    grd2_hdr = _headers(client, "GRD_02", "grd-02-pass!")
    adm_hdr = _headers(client, "ADM_01", "adm-01-pass!")

    reg = client.post(
        "/api/v1/student/fcm-token",
        json={"campus_reg_id": "STU_1", "fcm_token": "fid-stu-1", "role": "student"},
        headers=stu_hdr,
    )
    assert reg.status_code == 200

    resolve_pushes = []
    closed_pushes = []
    monkeypatch.setattr(
        fcm_service,
        "send_student_resolve_request_push",
        lambda tokens, **kwargs: resolve_pushes.append((tokens, kwargs)) or len(tokens),
    )
    monkeypatch.setattr(
        fcm_service,
        "send_student_sos_closed_push",
        lambda tokens, **kwargs: closed_pushes.append((tokens, kwargs)) or len(tokens),
    )

    inc_normal = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 26.78, "longitude": 80.99},
        headers=stu_hdr,
    ).json()["incident_id"]
    assert client.post(f"/api/v1/sos/{inc_normal}/acknowledge", headers=grd1_hdr).status_code == 200
    assert (
        client.post(
            f"/api/v1/sos/{inc_normal}/resolve-request",
            json={"outcome": "handled", "note": "Met student outside library"},
            headers=grd1_hdr,
        ).status_code
        == 200
    )
    assert len(resolve_pushes) == 1
    assert resolve_pushes[0][0] == ["fid-stu-1"]
    assert resolve_pushes[0][1]["incident_id"] == inc_normal
    assert resolve_pushes[0][1]["student_id"] == "STU_1"
    assert resolve_pushes[0][1]["requested_by"] == "GRD_01"

    assert (
        client.post(
            f"/api/v1/sos/{inc_normal}/admin-close",
            json={"reason": "Student confirmed safe with admin"},
            headers=adm_hdr,
        ).status_code
        == 200
    )
    assert len(closed_pushes) == 1
    assert closed_pushes[0][0] == ["fid-stu-1"]
    assert closed_pushes[0][1]["incident_id"] == inc_normal

    # Duress incident: student MUST NOT receive resolve-request pushes even if a guard asks;
    # admin close sends silent ASAP_SOS_CLOSED.
    resolve_pushes.clear()
    closed_pushes.clear()
    inc_duress = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 26.78, "longitude": 80.99},
        headers=stu_hdr,
    ).json()["incident_id"]
    assert (
        client.post(
            f"/api/v1/sos/{inc_duress}/cancel",
            json={"pin": "7395"},
            headers=stu_hdr,
        ).status_code
        == 200
    )
    assert client.post(f"/api/v1/sos/{inc_duress}/acknowledge", headers=grd2_hdr).status_code == 200
    # Already-duress incidents reject resolve-request (409) and never send a student push;
    # admin close sends silent ASAP_SOS_CLOSED.
    assert (
        client.post(
            f"/api/v1/sos/{inc_duress}/resolve-request",
            json={"outcome": "handled", "note": "Guard check"},
            headers=grd2_hdr,
        ).status_code
        == 409
    )
    assert resolve_pushes == []

    assert (
        client.post(
            f"/api/v1/sos/{inc_duress}/admin-close",
            json={"reason": "Supervisor cleared duress safely"},
            headers=adm_hdr,
        ).status_code
        == 200
    )
    assert len(closed_pushes) == 1
    assert closed_pushes[0][0] == ["fid-stu-1"]
    assert closed_pushes[0][1]["incident_id"] == inc_duress


def test_migration_008_and_schema_escalation_constraints():
    mig = Path("backend/migrations/008_batch_b_status_escalation.sql").read_text(
        encoding="utf-8"
    )
    schema = Path("backend/schema.sql").read_text(encoding="utf-8")

    for src in (mig, schema):
        assert "ack_deadline_at" in src
        assert "unacked_escalated_at" in src
        assert "idx_incidents_unacked_ack_deadline" in src
        assert "'unacknowledged_timeout'" in src
        assert "'ack_timeout_escalated'" in src

    assert "GRANT USAGE ON SCHEMA public TO service_role;" in mig
    assert "NOTIFY pgrst, 'reload schema';" in mig


def test_student_status_pushes_and_my_active_lifecycle(monkeypatch):
    _seed_campus_users()
    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    adm_hdr = _headers(client, "ADM_01", "adm-01-pass!")

    assert (
        client.post(
            "/api/v1/student/fcm-token",
            json={"campus_reg_id": "STU_1", "fcm_token": "fid-stu-status", "role": "student"},
            headers=stu_hdr,
        ).status_code
        == 200
    )

    status_pushes = []
    closed_pushes = []
    monkeypatch.setattr(
        fcm_service,
        "send_student_status_push",
        lambda tokens, **kwargs: status_pushes.append((tokens, kwargs)) or len(tokens),
    )
    monkeypatch.setattr(
        fcm_service,
        "send_student_sos_closed_push",
        lambda tokens, **kwargs: closed_pushes.append((tokens, kwargs)) or len(tokens),
    )

    # 1. Non-duress SOS: /my-active returns triggered -> acknowledged -> responding; pushes match server state
    trig = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 26.78, "longitude": 80.99},
        headers=stu_hdr,
    )
    assert trig.status_code == 201
    inc_id = trig.json()["incident_id"]

    active_1 = client.get("/api/v1/sos/my-active", headers=stu_hdr).json()
    assert active_1["has_active_incident"] is True
    assert active_1["lifecycle_state"] == "triggered"
    assert status_pushes == []

    assert client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=grd1_hdr).status_code == 200
    assert len(status_pushes) == 1
    assert status_pushes[0][0] == ["fid-stu-status"]
    assert status_pushes[0][1]["lifecycle_state"] == "acknowledged"
    assert status_pushes[0][1]["status_message"] == "Guard has seen your alert"

    active_2 = client.get("/api/v1/sos/my-active", headers=stu_hdr).json()
    assert active_2["lifecycle_state"] == "acknowledged"
    assert active_2["acknowledged_at"] is not None

    assert client.post(f"/api/v1/sos/{inc_id}/en-route", headers=grd1_hdr).status_code == 200
    assert len(status_pushes) == 2
    assert status_pushes[1][1]["lifecycle_state"] == "responding"
    assert status_pushes[1][1]["status_message"] == "Guard is on the way"

    active_3 = client.get("/api/v1/sos/my-active", headers=stu_hdr).json()
    assert active_3["lifecycle_state"] == "responding"
    assert active_3["responding_at"] is not None

    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/admin-close",
            json={"reason": "Guard escorted student to dorm"},
            headers=adm_hdr,
        ).status_code
        == 200
    )
    assert len(closed_pushes) == 1
    assert closed_pushes[0][1]["is_duress"] is False
    assert closed_pushes[0][1]["closed_reason"] == "Guard escorted student to dorm"

    # 2. Duress incident: student MUST receive ZERO status pushes on ack/en-route, and is_duress=True on admin close
    status_pushes.clear()
    closed_pushes.clear()
    duress_inc = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 26.78, "longitude": 80.99},
        headers=stu_hdr,
    ).json()["incident_id"]
    assert (
        client.post(
            f"/api/v1/sos/{duress_inc}/cancel",
            json={"pin": "7395"},
            headers=stu_hdr,
        ).status_code
        == 200
    )
    assert client.post(f"/api/v1/sos/{duress_inc}/acknowledge", headers=grd1_hdr).status_code == 200
    assert client.post(f"/api/v1/sos/{duress_inc}/en-route", headers=grd1_hdr).status_code == 200
    assert status_pushes == []

    duress_poll = client.get("/api/v1/sos/my-active", headers=stu_hdr).json()
    assert duress_poll["has_active_incident"] is False

    assert (
        client.post(
            f"/api/v1/sos/{duress_inc}/admin-close",
            json={"reason": "Admin verified duress resolution"},
            headers=adm_hdr,
        ).status_code
        == 200
    )
    assert len(closed_pushes) == 1
    assert closed_pushes[0][1]["is_duress"] is True


def test_unacknowledged_sos_auto_escalation_and_non_blocking_resolve(monkeypatch):
    _seed_campus_users()
    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    grd2_hdr = _headers(client, "GRD_02", "grd-02-pass!")
    grd_other_hdr = _headers(client, "GRD_OTHER", "grd-other-pass!")
    adm_hdr = _headers(client, "ADM_01", "adm-01-pass!")

    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": "tok-grd-1"},
            headers=grd1_hdr,
        ).status_code
        == 200
    )
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": "tok-grd-2"},
            headers=grd2_hdr,
        ).status_code
        == 200
    )
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": "tok-grd-other"},
            headers=grd_other_hdr,
        ).status_code
        == 200
    )

    review_pushes = []
    monkeypatch.setattr(
        fcm_service,
        "send_needs_admin_review_push",
        lambda tokens, **kwargs: review_pushes.append((list(tokens), kwargs)) or len(tokens),
    )

    monkeypatch.setenv("SOS_ACK_TIMEOUT_SECONDS", "15")
    trig = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 26.78, "longitude": 80.99},
        headers=stu_hdr,
    )
    assert trig.status_code == 201
    inc_id = trig.json()["incident_id"]

    # Before deadline: no escalation
    assert (
        backend_main._process_unacknowledged_escalations(
            now_iso="2020-01-01T00:00:00+00:00"
        )
        == []
    )
    assert review_pushes == []

    # After deadline (simulates backend restart / scheduler sweep): fires ONCE and never closes
    escalated_once = backend_main._process_unacknowledged_escalations(
        now_iso="2099-01-01T00:00:00+00:00"
    )
    assert len(escalated_once) == 1
    assert escalated_once[0]["incident_id"] == inc_id
    assert escalated_once[0]["status"] == "ACTIVE"
    assert escalated_once[0]["lifecycle_state"] == "triggered"
    assert escalated_once[0]["needs_admin_review"] is True
    assert escalated_once[0]["needs_admin_review_reason"] == "unacknowledged_timeout"
    assert escalated_once[0]["unacked_escalated_at"] is not None

    assert len(review_pushes) == 1
    sent_tokens, push_kwargs = review_pushes[0]
    assert set(sent_tokens) == {"tok-grd-1", "tok-grd-2"}
    assert "tok-grd-other" not in sent_tokens
    assert push_kwargs["reason"] == "unacknowledged_timeout"
    assert "is_duress" not in push_kwargs

    # Second sweep MUST NOT fire again
    assert (
        backend_main._process_unacknowledged_escalations(
            now_iso="2099-01-01T00:05:00+00:00"
        )
        == []
    )
    assert len(review_pushes) == 1

    # Audit log has 'ack_timeout_escalated' by system
    events = db.get_incident_events(inc_id)
    assert any(
        e["event_type"] == "ack_timeout_escalated" and e["actor_role"] == "system"
        for e in events
    )

    # Change #3: unacknowledged_timeout MUST NOT block guard Acknowledge -> En route -> Request Resolve!
    assert client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=grd1_hdr).status_code == 200
    assert client.post(f"/api/v1/sos/{inc_id}/en-route", headers=grd1_hdr).status_code == 200
    rr = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request",
        json={"outcome": "handled", "note": "Reached student after timeout alert"},
        headers=grd1_hdr,
    )
    assert rr.status_code == 200, rr.text
    assert rr.json()["resolve_request_status"] == "pending"

    # Rejecting by student sets blocking reason 'rejected_by_student' -> Request Resolve stays 409 blocked
    rej = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request/respond",
        json={"decision": "reject"},
        headers=stu_hdr,
    )
    assert rej.status_code == 200
    rr_blocked = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request",
        json={"outcome": "handled", "note": "Retry should block"},
        headers=grd2_hdr,
    )
    assert rr_blocked.status_code == 409
    assert rr_blocked.json()["conflict_reason"] == "needs_admin_review"

    # Duress unacknowledged SOS escalation must NOT leak is_duress in guard notification
    review_pushes.clear()
    duress_unacked = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 26.78, "longitude": 80.99, "is_duress": True},
        headers=stu_hdr,
    ).json()["incident_id"]
    escalated_duress = backend_main._process_unacknowledged_escalations(
        now_iso="2099-01-01T01:00:00+00:00"
    )
    assert any(i["incident_id"] == duress_unacked for i in escalated_duress)
    assert len(review_pushes) == 1
    assert "is_duress" not in review_pushes[0][1]


def test_student_fcm_status_and_closed_payload_formatting(monkeypatch):
    sent_payloads = []
    monkeypatch.setattr(
        fcm_service,
        "_send_multicast_data",
        lambda tokens, payload, **kw: sent_payloads.append((list(tokens), dict(payload))) or len(tokens),
    )
    fcm_service.send_student_status_push(
        ["fid-1"],
        incident_id="INC_X",
        student_id="STU_1",
        lifecycle_state="acknowledged",
        status_message="Guard has seen your alert",
    )
    fcm_service.send_student_sos_closed_push(
        ["fid-1"],
        incident_id="INC_X",
        student_id="STU_1",
        is_duress=False,
    )
    fcm_service.send_student_sos_closed_push(
        ["fid-1"],
        incident_id="INC_X",
        student_id="STU_1",
        is_duress=True,
    )
    assert sent_payloads[0][1]["type"] == "ASAP_STUDENT_STATUS"
    assert sent_payloads[0][1]["status_message"] == "Guard has seen your alert"
    assert sent_payloads[1][1]["type"] == "ASAP_SOS_CLOSED"
    assert sent_payloads[1][1]["is_duress"] == "false"
    assert sent_payloads[1][1]["status_message"] == "Resolved"
    assert sent_payloads[2][1]["is_duress"] == "true"
    assert sent_payloads[2][1]["status_message"] == ""


def test_migration_008_late_offline_duress_schema():
    mig = Path("backend/migrations/008_batch_b_status_escalation.sql").read_text(
        encoding="utf-8"
    )
    schema = Path("backend/schema.sql").read_text(encoding="utf-8")

    for src in (mig, schema):
        assert "duress_masked_guard_ids" in src
        assert "late_duress_reopened_at" in src
        assert "'late_offline_duress'" in src


def test_late_offline_duress_cancel_reopens_hides_involved_guards_and_is_idempotent(
    monkeypatch,
):
    import hmac

    _seed_campus_users()
    _create_user("GRD_03", "guard", "grd-03-pass!")
    _create_user("GRD_04", "guard", "grd-04-pass!")

    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    grd2_hdr = _headers(client, "GRD_02", "grd-02-pass!")
    grd3_hdr = _headers(client, "GRD_03", "grd-03-pass!")
    grd4_hdr = _headers(client, "GRD_04", "grd-04-pass!")
    grd_other_hdr = _headers(client, "GRD_OTHER", "grd-other-pass!")
    adm_hdr = _headers(client, "ADM_01", "adm-01-pass!")

    for token, hdr in (
        ("tok-g1", grd1_hdr),
        ("tok-g2", grd2_hdr),
        ("tok-g3", grd3_hdr),
        ("tok-g4", grd4_hdr),
        ("tok-other", grd_other_hdr),
    ):
        assert (
            client.post(
                "/api/v1/users/fcm-token",
                json={"fcm_token": token},
                headers=hdr,
            ).status_code
            == 200
        )

    duress_pushes = []
    update_pushes = []
    cancelled_pushes = []
    monkeypatch.setattr(
        fcm_service,
        "send_duress_escalated_push",
        lambda tokens, **kw: duress_pushes.append((list(tokens), kw)) or len(tokens),
    )
    monkeypatch.setattr(
        fcm_service,
        "send_incident_update_push",
        lambda tokens, **kw: update_pushes.append((list(tokens), kw)) or len(tokens),
    )
    monkeypatch.setattr(
        fcm_service,
        "send_sos_cancelled_push",
        lambda tokens, **kw: cancelled_pushes.append((list(tokens), kw)) or len(tokens),
    )

    import json

    assert (
        client.post(
            "/api/v1/auth/verify-pin",
            json={"pin": "4821"},
            headers=stu_hdr,
        ).status_code
        == 200
    )
    assert (
        client.post(
            "/api/v1/auth/verify-pin",
            json={"pin": "7395"},
            headers=stu_hdr,
        ).status_code
        == 200
    )
    user_rec = db.get_user_by_reg_id("STU_1")
    assert user_rec is not None and user_rec.get("offline_pin_bundle")
    bundle = json.loads(user_rec["offline_pin_bundle"])
    cap_nonce = bundle["cap_nonce"]
    duress_cap = hmac.new(
        auth.get_jwt_secret().encode("utf-8"),
        f"asap:offline_cap:duress:STU_1:{cap_nonce}".encode("utf-8"),
        hashlib.sha256,
    ).digest()
    real_cap = hmac.new(
        auth.get_jwt_secret().encode("utf-8"),
        f"asap:offline_cap:real:STU_1:{cap_nonce}".encode("utf-8"),
        hashlib.sha256,
    ).digest()

    trig = client.post(
        "/api/v1/sos/trigger",
        json={
            "client_sos_id": "OFFLINE_LATE_C1",
            "latitude": 26.78,
            "longitude": 80.99,
        },
        headers=stu_hdr,
    )
    assert trig.status_code == 201
    inc_id = trig.json()["incident_id"]

    # GRD_01 acknowledges, GRD_02 goes en route, GRD_03 requests resolve, ADM_01 closes FIRST
    assert client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=grd1_hdr).status_code == 200
    assert client.post(f"/api/v1/sos/{inc_id}/en-route", headers=grd2_hdr).status_code == 200
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/resolve-request",
            json={"outcome": "handled", "note": "Guard checked area"},
            headers=grd3_hdr,
        ).status_code
        == 200
    )

    clip_before = b"BEFORE_CLOSE_AUDIO"
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/audio",
            files={"file": ("c1.m4a", io.BytesIO(clip_before), "audio/mp4")},
            data={
                "chunk_index": 1,
                "sha256_hash": hashlib.sha256(clip_before).hexdigest(),
                "recorded_at": "2026-12-21T10:00:30Z",
            },
            headers=stu_hdr,
        ).status_code
        == 200
    )

    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/admin-close",
            json={"reason": "Closed before student offline duress arrived"},
            headers=adm_hdr,
        ).status_code
        == 200
    )
    assert client.get("/api/v1/sos/active", headers=adm_hdr).json() == []
    duress_pushes.clear()
    update_pushes.clear()
    cancelled_pushes.clear()

    # Rule 5: A valid REAL PIN synced late MUST NEVER reopen anything
    r_nonce = "real-late-nonce-1"
    r_ts = "2026-12-21T10:01:00Z"
    r_sig = hmac.new(
        real_cap,
        f"STU_1|OFFLINE_LATE_C1|STOP_ALL|{r_nonce}|{r_ts}".encode("utf-8"),
        hashlib.sha256,
    ).hexdigest()
    late_real = client.post(
        "/api/v1/sos/cancel-by-client",
        json={
            "client_sos_id": "OFFLINE_LATE_C1",
            "offline_proof": {
                "target_id": "OFFLINE_LATE_C1",
                "action": "STOP_ALL",
                "nonce": r_nonce,
                "issued_at": r_ts,
                "signature": r_sig,
            },
        },
        headers=stu_hdr,
    )
    assert late_real.status_code == 200
    assert late_real.json()["action"] == "STOP_ALL"
    assert late_real.json()["status"] == "RESOLVED"
    assert client.get("/api/v1/sos/active", headers=adm_hdr).json() == []
    assert duress_pushes == []

    # Rule 1 & 2: Late offline duress cancel via cancel-by-client reopens as DURESS_ACTIVE!
    d_nonce = "duress-late-nonce-1"
    d_ts = "2026-12-21T10:02:00Z"
    d_sig = hmac.new(
        duress_cap,
        f"STU_1|OFFLINE_LATE_C1|FAKE_CANCEL_CONTINUE_SILENTLY|{d_nonce}|{d_ts}".encode("utf-8"),
        hashlib.sha256,
    ).hexdigest()
    late_duress = client.post(
        "/api/v1/sos/cancel-by-client",
        json={
            "client_sos_id": "OFFLINE_LATE_C1",
            "offline_proof": {
                "target_id": "OFFLINE_LATE_C1",
                "action": "FAKE_CANCEL_CONTINUE_SILENTLY",
                "nonce": d_nonce,
                "issued_at": d_ts,
                "signature": d_sig,
            },
        },
        headers=stu_hdr,
    )
    assert late_duress.status_code == 200
    assert late_duress.json()["action"] == "FAKE_CANCEL_CONTINUE_SILENTLY"
    assert late_duress.json()["status"] == "ACTIVE"

    # Admin sees DURESS_ACTIVE + needs_admin_review = True ("late_offline_duress")
    adm_list = client.get("/api/v1/sos/active", headers=adm_hdr).json()
    assert len(adm_list) == 1
    assert adm_list[0]["incident_id"] == inc_id
    assert adm_list[0]["status"] == "DURESS_ACTIVE"
    assert adm_list[0]["is_duress"] is True
    assert adm_list[0]["needs_admin_review"] is True
    assert adm_list[0]["needs_admin_review_reason"] == "late_offline_duress"

    # Only GRD_04 (uninvolved guard on same campus) receives ASAP_DURESS_ALERT push;
    # GRD_01, GRD_02, GRD_03 and GRD_OTHER must NOT receive pushes
    assert len(duress_pushes) == 1
    assert duress_pushes[0][0] == ["tok-g4"]
    assert duress_pushes[0][1]["needs_admin_review_reason"] == "late_offline_duress"
    assert set(duress_pushes[0][1]["excluded_guard_ids"]) == {
        "GRD_01",
        "GRD_02",
        "GRD_03",
    }

    # GRD_04 sees reopened DURESS_ACTIVE incident in list; GRD_01/02/03 see [] and get 409 closed
    g4_list = client.get("/api/v1/sos/active", headers=grd4_hdr).json()
    assert len(g4_list) == 1 and g4_list[0]["incident_id"] == inc_id
    for hidden_hdr in (grd1_hdr, grd2_hdr, grd3_hdr):
        assert client.get("/api/v1/sos/active", headers=hidden_hdr).json() == []
        for path in ("acknowledge", "en-route", "resolve-request"):
            kw = (
                {"json": {"outcome": "handled", "note": "x"}}
                if path == "resolve-request"
                else {}
            )
            resp = client.post(f"/api/v1/sos/{inc_id}/{path}", headers=hidden_hdr, **kw)
            assert resp.status_code == 409
            assert resp.json()["conflict_reason"] == "already_resolved"

    # Covert audio uploads continue and appear to Admin/GRD_04 while hidden from GRD_01/02/03
    clip_after = b"COVERT_AFTER_REOPEN_AUDIO"
    aud2 = client.post(
        f"/api/v1/sos/{inc_id}/audio",
        files={"file": ("c2.m4a", io.BytesIO(clip_after), "audio/mp4")},
        data={
            "chunk_index": 2,
            "sha256_hash": hashlib.sha256(clip_after).hexdigest(),
            "recorded_at": "2099-01-01T00:05:00Z",
        },
        headers=stu_hdr,
    )
    assert aud2.status_code == 200
    assert aud2.json()["incident_closed"] is False

    # Student /my-active shows nothing for DURESS_ACTIVE
    my_active = client.get(f"/api/v1/sos/my-active?incident_id={inc_id}", headers=stu_hdr).json()
    assert my_active["has_active_incident"] is False
    assert my_active["explicitly_closed"] is False

    # Rule 4a: Repeated late duress sync MUST NOT alert twice
    duress_pushes.clear()
    retry_duress = client.post(
        f"/api/v1/sos/{inc_id}/cancel",
        json={
            "offline_proof": {
                "target_id": inc_id,
                "action": "FAKE_CANCEL_CONTINUE_SILENTLY",
                "nonce": "duress-repeat-nonce",
                "issued_at": d_ts,
                "signature": hmac.new(
                    duress_cap,
                    f"STU_1|{inc_id}|FAKE_CANCEL_CONTINUE_SILENTLY|duress-repeat-nonce|{d_ts}".encode("utf-8"),
                    hashlib.sha256,
                ).hexdigest(),
            },
        },
        headers=stu_hdr,
    )
    assert retry_duress.status_code == 200
    assert retry_duress.json()["action"] == "FAKE_CANCEL_CONTINUE_SILENTLY"
    assert duress_pushes == []

    # Rule 4b: Admin closes reopened duress incident -> stays closed even on another duress sync
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/admin-close",
            json={"reason": "Verified student safety after late offline duress"},
            headers=adm_hdr,
        ).status_code
        == 200
    )
    # Hidden guards were NOT sent ASAP_SOS_CANCELLED on admin close; uninvolved GRD_04 gets closure
    assert len(cancelled_pushes) == 1
    assert cancelled_pushes[0][0] == ["tok-g4"]

    duress_pushes.clear()
    after_admin_retry = client.post(
        f"/api/v1/sos/{inc_id}/cancel",
        json={"pin": "7395"},
        headers=stu_hdr,
    )
    assert after_admin_retry.status_code == 200
    assert after_admin_retry.json()["action"] == "FAKE_CANCEL_CONTINUE_SILENTLY"
    assert duress_pushes == []
    assert client.get("/api/v1/sos/active", headers=adm_hdr).json() == []


def test_late_offline_duress_resolve_confirm_and_legacy_guard_resolved_hiding(
    monkeypatch,
):
    import hmac
    import json

    _seed_campus_users()
    _create_user("GRD_03", "guard", "grd-03-pass!")
    stu_hdr = _headers(client, "STU_1", "stu-1-pass!")
    grd1_hdr = _headers(client, "GRD_01", "grd-01-pass!")
    grd2_hdr = _headers(client, "GRD_02", "grd-02-pass!")
    grd3_hdr = _headers(client, "GRD_03", "grd-03-pass!")
    adm_hdr = _headers(client, "ADM_01", "adm-01-pass!")

    for token, hdr in (("tok-g1", grd1_hdr), ("tok-g2", grd2_hdr), ("tok-g3", grd3_hdr)):
        assert client.post("/api/v1/users/fcm-token", json={"fcm_token": token}, headers=hdr).status_code == 200

    duress_pushes = []
    update_pushes = []
    monkeypatch.setattr(
        fcm_service,
        "send_duress_escalated_push",
        lambda tokens, **kw: duress_pushes.append((list(tokens), kw)) or len(tokens),
    )
    monkeypatch.setattr(
        fcm_service,
        "send_incident_update_push",
        lambda tokens, **kw: update_pushes.append((list(tokens), kw)) or len(tokens),
    )

    assert (
        client.post(
            "/api/v1/auth/verify-pin",
            json={"pin": "4821"},
            headers=stu_hdr,
        ).status_code
        == 200
    )
    assert (
        client.post(
            "/api/v1/auth/verify-pin",
            json={"pin": "7395"},
            headers=stu_hdr,
        ).status_code
        == 200
    )
    user_rec = db.get_user_by_reg_id("STU_1")
    assert user_rec is not None and user_rec.get("offline_pin_bundle")
    cap_nonce = json.loads(user_rec["offline_pin_bundle"])["cap_nonce"]
    duress_cap = hmac.new(
        auth.get_jwt_secret().encode("utf-8"),
        f"asap:offline_cap:duress:STU_1:{cap_nonce}".encode("utf-8"),
        hashlib.sha256,
    ).digest()

    inc_id = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 26.78, "longitude": 80.99},
        headers=stu_hdr,
    ).json()["incident_id"]

    # Simulate legacy guard-resolved state where GRD_01 resolved it without admin_close
    assert client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=grd1_hdr).status_code == 200
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/resolve-request",
            json={"outcome": "handled", "note": "Guard checked student"},
            headers=grd1_hdr,
        ).status_code
        == 200
    )
    # Also simulate GRD_03 as historical guard resolver + closed via admin_close on inc_id
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/admin-close",
            json={"reason": "Admin closed after timeout"},
            headers=adm_hdr,
        ).status_code
        == 200
    )
    with db._local_lifecycle_lock:
        db.local_incidents_db[inc_id]["resolved_by"] = "GRD_03"
        db.local_incidents_db[inc_id]["admin_closed_by"] = None

    # Rule 5: Real PIN synced late via resolve-request/respond stays RESOLVED
    late_real = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request/respond",
        json={"decision": "confirm", "pin": "4821"},
        headers=stu_hdr,
    )
    assert late_real.status_code == 200
    assert late_real.json()["action"] == "STOP_ALL"
    assert late_real.json()["status"] == "RESOLVED"
    assert client.get("/api/v1/sos/active", headers=adm_hdr).json() == []

    # Rule 1 & 2: Late offline duress via resolve-request/respond reopens, hides GRD_01 & GRD_03, alerts ONLY GRD_02!
    duress_pushes.clear()
    update_pushes.clear()
    nonce = "res-late-dur-1"
    ts = "2026-12-21T10:05:00Z"
    sig = hmac.new(
        duress_cap,
        f"STU_1|{inc_id}|FAKE_CANCEL_CONTINUE_SILENTLY|{nonce}|{ts}".encode("utf-8"),
        hashlib.sha256,
    ).hexdigest()
    late_duress_res = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request/respond",
        json={
            "decision": "confirm",
            "offline_proof": {
                "target_id": inc_id,
                "action": "FAKE_CANCEL_CONTINUE_SILENTLY",
                "nonce": nonce,
                "issued_at": ts,
                "signature": sig,
            },
        },
        headers=stu_hdr,
    )
    assert late_duress_res.status_code == 200
    assert late_duress_res.json()["action"] == "FAKE_CANCEL_CONTINUE_SILENTLY"

    assert len(duress_pushes) == 1
    assert duress_pushes[0][0] == ["tok-g2"]
    assert client.get("/api/v1/sos/active", headers=grd1_hdr).json() == []
    assert client.get("/api/v1/sos/active", headers=grd3_hdr).json() == []
    assert len(client.get("/api/v1/sos/active", headers=grd2_hdr).json()) == 1
    assert len(client.get("/api/v1/sos/active", headers=adm_hdr).json()) == 1

    # When GRD_02 marks en-route, hidden guards GRD_01 & GRD_03 STILL receive ZERO pushes!
    assert client.post(f"/api/v1/sos/{inc_id}/en-route", headers=grd2_hdr).status_code == 200
    assert len(update_pushes) == 1
    assert update_pushes[0][0] == ["tok-g2"]

    # Repeated confirm duress -> zero second push
    duress_pushes.clear()
    client.post(
        f"/api/v1/sos/{inc_id}/resolve-request/respond",
        json={"decision": "confirm", "pin": "7395"},
        headers=stu_hdr,
    )
    assert duress_pushes == []

    # Admin closes reopened duress -> later duress resolve confirm stays closed
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/admin-close",
            json={"reason": "Final close after late duress confirm"},
            headers=adm_hdr,
        ).status_code
        == 200
    )
    duress_pushes.clear()
    after_close_confirm = client.post(
        f"/api/v1/sos/{inc_id}/resolve-request/respond",
        json={"decision": "confirm", "pin": "7395"},
        headers=stu_hdr,
    )
    assert after_close_confirm.status_code == 200
    assert after_close_confirm.json()["action"] == "FAKE_CANCEL_CONTINUE_SILENTLY"
    assert duress_pushes == []
    assert client.get("/api/v1/sos/active", headers=adm_hdr).json() == []
