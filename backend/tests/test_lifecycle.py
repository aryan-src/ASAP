from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
from pathlib import Path
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from backend import auth, db, fcm_service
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

    resolved = client.post(
        f"/api/v1/sos/{inc_id}/resolve",
        json={"outcome": "referred_112", "note": "Escorted to ambulance"},
        headers=grd2_hdr,
    )
    assert resolved.status_code == 200
    res_data = resolved.json()
    assert res_data["status"] == "RESOLVED"
    assert res_data["lifecycle_state"] == "resolved"
    assert res_data["actor_id"] == "GRD_02"
    assert res_data["is_original_handler"] is False
    assert res_data["resolved_by"] == "GRD_02"
    assert res_data["resolved_outcome"] == "referred_112"
    assert res_data["resolved_note"] == "Escorted to ambulance"

    # Active feed drops resolved incident
    assert client.get("/api/v1/sos/active", headers=grd1_hdr).json() == []

    # Append-only incident_events captured every actor and transition in order
    events = db.get_incident_events(inc_id)
    assert [
        (e["event_type"], e["actor_id"], e["actor_role"]) for e in events
    ] == [
        ("triggered", "STU_1", "student"),
        ("acknowledged", "GRD_01", "guard"),
        ("responding", "GRD_02", "guard"),
        ("resolved", "GRD_02", "guard"),
    ]
    assert events[2]["metadata"]["is_original_handler"] is False
    assert events[3]["metadata"]["outcome"] == "referred_112"
    assert events[3]["metadata"]["note"] == "Escorted to ambulance"

    # Every campus update push reached both campus guards without coordinates
    update_pushes = [p for p in pushes if p[0] == "ASAP_INCIDENT_UPDATE"]
    assert [p[2]["lifecycle_state"] for p in update_pushes] == [
        "acknowledged",
        "responding",
        "resolved",
    ]
    for _, tokens, kw in update_pushes:
        assert set(tokens) == {"tok_grd_01", "tok_grd_02"}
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
            f"/api/v1/sos/{inc_id}/resolve",
            json={"outcome": "handled"},
        ).status_code
        == 401
    )

    # 403 student & other-campus guard
    for bad_hdr in (stu_hdr, other_grd_hdr):
        assert client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=bad_hdr).status_code == 403
        assert client.post(f"/api/v1/sos/{inc_id}/en-route", headers=bad_hdr).status_code == 403
        assert (
            client.post(
                f"/api/v1/sos/{inc_id}/resolve",
                json={"outcome": "handled"},
                headers=bad_hdr,
            ).status_code
            == 403
        )

    # 404 missing incident
    assert client.post("/api/v1/sos/INC_MISSING/acknowledge", headers=grd1_hdr).status_code == 404

    # Cannot skip triggered -> en-route or triggered -> resolve
    skip_enr = client.post(f"/api/v1/sos/{inc_id}/en-route", headers=grd1_hdr)
    assert skip_enr.status_code == 409
    assert skip_enr.json()["conflict_reason"] == "not_acknowledged"

    skip_res = client.post(
        f"/api/v1/sos/{inc_id}/resolve",
        json={"outcome": "handled"},
        headers=grd1_hdr,
    )
    assert skip_res.status_code == 409
    assert skip_res.json()["conflict_reason"] == "not_responding"

    # Admin can advance any campus, still obeying strict sequence
    assert client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=adm_hdr).status_code == 200
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/resolve",
            json={"outcome": "handled"},
            headers=adm_hdr,
        ).status_code
        == 409
    )
    assert client.post(f"/api/v1/sos/{inc_id}/en-route", headers=adm_hdr).status_code == 200

    # No backwards / duplicate transitions from responding
    dup_ack = client.post(f"/api/v1/sos/{inc_id}/acknowledge", headers=grd1_hdr)
    assert dup_ack.status_code == 409
    assert dup_ack.json()["conflict_reason"] == "already_acknowledged"
    assert dup_ack.json()["acknowledged_by"] == "ADM_01"

    dup_enr = client.post(f"/api/v1/sos/{inc_id}/en-route", headers=grd1_hdr)
    assert dup_enr.status_code == 409
    assert dup_enr.json()["conflict_reason"] == "already_responding"

    # Student-only outcome cannot be spoofed by responder
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/resolve",
            json={"outcome": "student_cancelled"},
            headers=grd1_hdr,
        ).status_code
        == 422
    )

    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/resolve",
            json={"outcome": "false_alarm"},
            headers=grd1_hdr,
        ).status_code
        == 200
    )

    # No transition allowed after resolved
    for path, body in (
        ("acknowledge", None),
        ("en-route", None),
        ("resolve", {"outcome": "handled"}),
    ):
        resp = client.post(f"/api/v1/sos/{inc_id}/{path}", json=body, headers=adm_hdr)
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

    # 3. Student real-PIN cancel during acknowledged -> stops incident for everyone & sends ASAP_SOS_CANCELLED
    assert (
        client.post(
            f"/api/v1/sos/{inc_duress}/cancel",
            json={"pin": "4821"},
            headers=stu_hdr,
        ).status_code
        == 200
    )
    assert client.get("/api/v1/sos/active", headers=grd1_hdr).json() == []
    assert [p["incident_id"] for p in sent_pushes if p.get("type") == "ASAP_SOS_CANCELLED"] == [
        inc_duress
    ]

    # Verify zero pushes anywhere ever carry raw coordinates
    for payload in sent_pushes:
        assert "latitude" not in payload
        assert "longitude" not in payload
