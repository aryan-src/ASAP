import base64
import hashlib
import io
import json
from types import SimpleNamespace
import pytest
from fastapi.testclient import TestClient

from backend import auth, db, fcm_service
from backend.main import app


def create_test_user(
    user_id: str,
    role: str,
    password: str,
    full_name: str = "Test User",
    campus_id: str | None = db.MOCK_CAMPUS_ID,
    real_pin: str | None = None,
    duress_pin: str | None = None,
):
    resolved_campus = None if role == "admin" else campus_id
    return db.upsert_user(
        campus_reg_id=user_id,
        full_name=full_name,
        role=role,
        campus_id=resolved_campus,
        password_hash=auth.hash_secret(password),
        real_pin_hash=auth.hash_secret(real_pin) if real_pin else None,
        duress_pin_hash=auth.hash_secret(duress_pin) if duress_pin else None,
    )


def login_headers(client_inst: TestClient, user_id: str, password: str) -> dict[str, str]:
    resp = client_inst.post(
        "/api/v1/auth/login",
        json={"user_id": user_id, "password": password},
    )
    assert resp.status_code == 200, resp.text
    token = resp.json()["access_token"]
    return {"Authorization": f"Bearer {token}"}


@pytest.fixture(autouse=True)
def clean_db(monkeypatch):
    """Force isolated in-memory mode and reset local database, mock campus & limiter before every test."""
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


def test_health_check():
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json() == {"status": "ASAP backend alive"}


def test_sos_trigger_creates_incident():
    create_test_user(
        "STU_ALPHA",
        "student",
        "stu-alpha-pass!",
        full_name="Alpha Student",
        real_pin="4821",
        duress_pin="7395",
    )
    headers = login_headers(client, "STU_ALPHA", "stu-alpha-pass!")

    payload = {
        "latitude": 10.0,
        "longitude": 10.0,
        "timestamp": "2026-11-25T22:15:00Z",
        "battery_level": 85,
        "is_duress": False,
    }
    response = client.post("/api/v1/sos/trigger", json=payload, headers=headers)
    assert response.status_code == 201

    data = response.json()
    assert "incident_id" in data
    assert data["status"] == "ACTIVE"
    assert data["visual_otp_color"].startswith("#")
    assert len(data["visual_otp_code"].split()) == 2
    assert data["nearest_haven"] is not None
    assert data["nearest_haven"]["id"] == "MOCK_SANC_01"


def test_audio_upload_verified_hash():
    create_test_user(
        "STU_ALPHA",
        "student",
        "stu-alpha-pass!",
        real_pin="4821",
        duress_pin="7395",
    )
    create_test_user("GRD_TEST", "guard", "guard-test-pass!")
    stu_headers = login_headers(client, "STU_ALPHA", "stu-alpha-pass!")
    guard_headers = login_headers(client, "GRD_TEST", "guard-test-pass!")

    # 1. Trigger SOS
    trigger_resp = client.post(
        "/api/v1/sos/trigger",
        json={
            "latitude": 10.0,
            "longitude": 10.0,
            "battery_level": 80,
        },
        headers=stu_headers,
    )
    incident_id = trigger_resp.json()["incident_id"]

    # 2. Prepare sample audio bytes and true SHA-256 hash
    sample_audio = b"MOCK_AAC_AUDIO_DATA_CHUNK_1_TEST_BYTES"
    correct_hash = hashlib.sha256(sample_audio).hexdigest()

    response = client.post(
        f"/api/v1/sos/{incident_id}/audio",
        files={"file": ("chunk_1.m4a", io.BytesIO(sample_audio), "audio/mp4")},
        data={
            "chunk_index": 1,
            "sha256_hash": correct_hash,
            "recorded_at": "2026-11-25T22:15:30Z",
        },
        headers=stu_headers,
    )
    assert response.status_code == 200
    data = response.json()
    assert data["status"] == "saved"
    assert data["chunk_index"] == 1
    assert data["storage_path"] == f"{incident_id}_chunk_1.m4a"
    assert "audio_url" not in data
    assert data["hash_verified"] is True

    # 3. Verify active endpoint returns nested audio_evidence metadata (no URLs)
    active_resp = client.get("/api/v1/sos/active", headers=guard_headers)
    assert active_resp.status_code == 200
    active_list = active_resp.json()
    assert len(active_list) == 1
    assert len(active_list[0]["audio_evidence"]) == 1
    assert active_list[0]["audio_evidence"][0]["chunk_index"] == 1
    assert active_list[0]["audio_evidence"][0]["storage_path"] == f"{incident_id}_chunk_1.m4a"
    assert "audio_url" not in active_list[0]["audio_evidence"][0]
    assert active_list[0]["audio_evidence"][0]["hash_verified"] is True


def test_audio_upload_tampered_hash_fails_verification():
    create_test_user(
        "STU_ALPHA",
        "student",
        "stu-alpha-pass!",
        real_pin="4821",
        duress_pin="7395",
    )
    stu_headers = login_headers(client, "STU_ALPHA", "stu-alpha-pass!")

    # 1. Trigger SOS
    trigger_resp = client.post(
        "/api/v1/sos/trigger",
        json={
            "latitude": 10.0,
            "longitude": 10.0,
        },
        headers=stu_headers,
    )
    incident_id = trigger_resp.json()["incident_id"]

    sample_audio = b"ACTUAL_RECORDED_AUDIO_STREAM"
    tampered_hash = "0000000000000000000000000000000000000000000000000000000000000000"

    response = client.post(
        f"/api/v1/sos/{incident_id}/audio",
        files={"file": ("chunk_1.m4a", io.BytesIO(sample_audio), "audio/mp4")},
        data={
            "chunk_index": 1,
            "sha256_hash": tampered_hash,
            "recorded_at": "2026-11-25T22:15:30Z",
        },
        headers=stu_headers,
    )
    assert response.status_code == 200
    assert response.json()["hash_verified"] is False


def test_cancel_invalid_pin():
    create_test_user(
        "STU_ALPHA",
        "student",
        "stu-alpha-pass!",
        real_pin="4821",
        duress_pin="7395",
    )
    stu_headers = login_headers(client, "STU_ALPHA", "stu-alpha-pass!")

    trigger_resp = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_headers,
    )
    incident_id = trigger_resp.json()["incident_id"]

    response = client.post(
        f"/api/v1/sos/{incident_id}/cancel",
        json={"pin": "0000"},
        headers=stu_headers,
    )
    assert response.status_code == 403
    assert response.json()["detail"] == "Invalid PIN"


def test_duress_pin_protocol():
    create_test_user(
        "STU_ALPHA",
        "student",
        "stu-alpha-pass!",
        real_pin="4821",
        duress_pin="7395",
    )
    create_test_user("GRD_TEST", "guard", "guard-test-pass!")
    stu_headers = login_headers(client, "STU_ALPHA", "stu-alpha-pass!")
    guard_headers = login_headers(client, "GRD_TEST", "guard-test-pass!")

    trigger_resp = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_headers,
    )
    incident_id = trigger_resp.json()["incident_id"]

    # Enter student's Duress PIN
    response = client.post(
        f"/api/v1/sos/{incident_id}/cancel",
        json={"pin": "7395"},
        headers=stu_headers,
    )
    assert response.status_code == 200
    data = response.json()
    assert data["action"] == "FAKE_CANCEL_CONTINUE_SILENTLY"
    assert data["status"] == "ACTIVE"

    # Must still appear in GET /api/v1/sos/active with is_duress = True
    active_resp = client.get("/api/v1/sos/active", headers=guard_headers)
    active_incidents = active_resp.json()
    assert len(active_incidents) == 1
    assert active_incidents[0]["incident_id"] == incident_id
    assert active_incidents[0]["is_duress"] is True
    assert active_incidents[0]["status"] == "ACTIVE"


def test_real_pin_cancels_incident():
    create_test_user(
        "STU_ALPHA",
        "student",
        "stu-alpha-pass!",
        real_pin="4821",
        duress_pin="7395",
    )
    create_test_user("GRD_TEST", "guard", "guard-test-pass!")
    stu_headers = login_headers(client, "STU_ALPHA", "stu-alpha-pass!")
    guard_headers = login_headers(client, "GRD_TEST", "guard-test-pass!")

    trigger_resp = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_headers,
    )
    incident_id = trigger_resp.json()["incident_id"]

    # Enter student's Real PIN
    response = client.post(
        f"/api/v1/sos/{incident_id}/cancel",
        json={"pin": "4821"},
        headers=stu_headers,
    )
    assert response.status_code == 200
    data = response.json()
    assert data["action"] == "STOP_ALL"
    assert data["status"] == "RESOLVED"

    # Must NOT appear in GET /api/v1/sos/active
    active_resp = client.get("/api/v1/sos/active", headers=guard_headers)
    assert len(active_resp.json()) == 0


def test_get_sanctuaries_returns_six_havens():
    create_test_user(
        "STU_ALPHA",
        "student",
        "stu-alpha-pass!",
        real_pin="4821",
        duress_pin="7395",
    )
    stu_headers = login_headers(client, "STU_ALPHA", "stu-alpha-pass!")

    response = client.get("/api/v1/sanctuaries", headers=stu_headers)
    assert response.status_code == 200
    items = response.json()
    assert len(items) == 6
    assert items[0]["id"] == "MOCK_SANC_01"
    assert items[0]["campus_id"] == db.MOCK_CAMPUS_ID
    assert "latitude" in items[0] and "longitude" in items[0]


def test_serve_dashboard_html():
    response = client.get("/dashboard")
    assert response.status_code == 200
    assert "text/html" in response.headers["content-type"]
    assert "Project ASAP" in response.text


def test_register_fcm_token_and_dispatch_on_sos(monkeypatch):
    dispatched = []

    def fake_send_push(tokens, incident_data):
        dispatched.append((list(tokens), incident_data["incident_id"]))
        return len(tokens)

    monkeypatch.setattr(fcm_service, "send_emergency_push", fake_send_push)

    create_test_user(
        "STU_ALPHA",
        "student",
        "stu-alpha-pass!",
        real_pin="4821",
        duress_pin="7395",
    )
    create_test_user("GRD_TEST", "guard", "guard-test-pass!")
    stu_headers = login_headers(client, "STU_ALPHA", "stu-alpha-pass!")
    guard_headers = login_headers(client, "GRD_TEST", "guard-test-pass!")

    # Register Guard device FCM token (as authenticated guard)
    reg_resp = client.post(
        "/api/v1/users/fcm-token",
        json={
            "campus_reg_id": "GRD_TEST",
            "fcm_token": "fake-guard-token-abc",
            "role": "guard",
        },
        headers=guard_headers,
    )
    assert reg_resp.status_code == 200
    assert reg_resp.json()["status"] == "registered"

    # Student attempting to register an FCM token must be denied (403)
    stu_reg_resp = client.post(
        "/api/v1/users/fcm-token",
        json={
            "campus_reg_id": "STU_ALPHA",
            "fcm_token": "fake-student-token-xyz",
            "role": "student",
        },
        headers=stu_headers,
    )
    assert stu_reg_resp.status_code == 403

    # Trigger SOS and confirm only GRD_TEST token received the background push
    sos_resp = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_headers,
    )
    assert sos_resp.status_code == 201
    incident_id = sos_resp.json()["incident_id"]

    assert len(dispatched) == 1
    assert dispatched[0][0] == ["fake-guard-token-abc"]
    assert dispatched[0][1] == incident_id

    # Guard unregisters their own FCM token -> future SOS receives no push for GRD_TEST
    unreg_resp = client.delete("/api/v1/users/fcm-token", headers=guard_headers)
    assert unreg_resp.status_code == 200
    assert unreg_resp.json() == {
        "status": "unregistered",
        "campus_reg_id": "GRD_TEST",
        "role": "guard",
    }

    sos_after = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_headers,
    )
    assert sos_after.status_code == 201
    assert len(dispatched) == 1  # No push dispatched after token cleared


def test_registering_same_fcm_token_moves_ownership_from_previous_guard(monkeypatch):
    dispatched = []

    def fake_send_push(tokens, incident_data):
        dispatched.append((list(tokens), incident_data["incident_id"]))
        return len(tokens)

    monkeypatch.setattr(fcm_service, "send_emergency_push", fake_send_push)

    db.upsert_campus(
        {
            "id": "campus_one",
            "name": "Campus One",
            "center_lat": 11.0,
            "center_lon": 21.0,
            "radius_m": 500.0,
            "min_radius_m": 0.0,
            "is_active": True,
        }
    )
    db.upsert_campus(
        {
            "id": "campus_two",
            "name": "Campus Two",
            "center_lat": 12.0,
            "center_lon": 22.0,
            "radius_m": 500.0,
            "min_radius_m": 0.0,
            "is_active": True,
        }
    )
    create_test_user("STU_C1", "student", "stu-c1-pass!", campus_id="campus_one")
    create_test_user("GRD_01", "guard", "grd-01-pass!", campus_id="campus_one")
    create_test_user("GRD_02", "guard", "grd-02-pass!", campus_id="campus_one")
    create_test_user("GRD_03", "guard", "grd-03-pass!", campus_id="campus_two")
    create_test_user("STU_C2", "student", "stu-c2-pass!", campus_id="campus_two")

    stu_headers = login_headers(client, "STU_C1", "stu-c1-pass!")
    grd1_headers = login_headers(client, "GRD_01", "grd-01-pass!")
    grd2_headers = login_headers(client, "GRD_02", "grd-02-pass!")
    grd3_headers = login_headers(client, "GRD_03", "grd-03-pass!")
    stu2_headers = login_headers(client, "STU_C2", "stu-c2-pass!")

    shared_token = "shared-device-fcm-token-999"

    # GRD_01 registers token first on campus_one
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": shared_token},
            headers=grd1_headers,
        ).status_code
        == 200
    )
    assert db.get_user_by_reg_id("GRD_01")["fcm_token"] == shared_token

    # GRD_02 logs in on the same device and registers the same token -> clears GRD_01
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": shared_token},
            headers=grd2_headers,
        ).status_code
        == 200
    )
    assert db.get_user_by_reg_id("GRD_01")["fcm_token"] is None
    assert db.get_user_by_reg_id("GRD_02")["fcm_token"] == shared_token
    assert [
        u["campus_reg_id"]
        for u in (
            db.get_user_by_reg_id("GRD_01"),
            db.get_user_by_reg_id("GRD_02"),
            db.get_user_by_reg_id("GRD_03"),
        )
        if u["fcm_token"] == shared_token
    ] == ["GRD_02"]

    # SOS on campus_one dispatches once (for GRD_02 only)
    sos_c1_first = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 11.0, "longitude": 21.0},
        headers=stu_headers,
    )
    assert sos_c1_first.status_code == 201
    assert len(dispatched) == 1
    assert dispatched[0][0] == [shared_token]

    # Same token moves to GRD_03 on campus_two -> clears GRD_02; campus_one gets 0 pushes
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": shared_token},
            headers=grd3_headers,
        ).status_code
        == 200
    )
    assert db.get_user_by_reg_id("GRD_01")["fcm_token"] is None
    assert db.get_user_by_reg_id("GRD_02")["fcm_token"] is None
    assert db.get_user_by_reg_id("GRD_03")["fcm_token"] == shared_token

    sos_c1_after = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 11.0, "longitude": 21.0},
        headers=stu_headers,
    )
    assert sos_c1_after.status_code == 201
    assert len(dispatched) == 1  # No push to campus_one (GRD_01/GRD_02)

    sos_c2 = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 12.0, "longitude": 22.0},
        headers=stu2_headers,
    )
    assert sos_c2.status_code == 201
    assert len(dispatched) == 2
    assert dispatched[1][0] == [shared_token]

    # Guard logout clears GRD_03's token -> future campus_two SOS sends 0 pushes
    assert client.delete("/api/v1/users/fcm-token", headers=grd3_headers).status_code == 200
    assert db.get_user_by_reg_id("GRD_03")["fcm_token"] is None
    sos_c2_after = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 12.0, "longitude": 22.0},
        headers=stu2_headers,
    )
    assert sos_c2_after.status_code == 201
    assert len(dispatched) == 2


def test_fcm_parse_credentials_json_raw_and_base64():
    sample_sa = {
        "type": "service_account",
        "project_id": "asap-test-proj",
        "private_key": "-----BEGIN PRIVATE KEY-----\nTEST\n-----END PRIVATE KEY-----\n",
        "client_email": "firebase@asap-test-proj.iam.gserviceaccount.com",
    }
    raw_json = json.dumps(sample_sa)
    encoded_b64 = base64.b64encode(raw_json.encode("utf-8")).decode("utf-8")

    assert fcm_service._parse_credentials_json(raw_json)["project_id"] == "asap-test-proj"
    assert fcm_service._parse_credentials_json(encoded_b64)["project_id"] == "asap-test-proj"
    assert fcm_service._parse_credentials_json("{not-json}") is None
    assert fcm_service._parse_credentials_json(json.dumps({"project_id": "missing-fields"})) is None


def test_fcm_init_from_env_json_and_dispatch_logging(monkeypatch, capsys):
    sample_sa = {
        "type": "service_account",
        "project_id": "asap-cloud-proj",
        "private_key": "-----BEGIN PRIVATE KEY-----\nTEST\n-----END PRIVATE KEY-----\n",
        "client_email": "firebase@asap-cloud-proj.iam.gserviceaccount.com",
    }
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "0")
    monkeypatch.setenv("FIREBASE_CREDENTIALS_JSON", json.dumps(sample_sa))
    fcm_service.reset_fcm_state()

    fake_app = object()
    monkeypatch.setattr(fcm_service.firebase_admin, "_apps", {})
    monkeypatch.setattr(fcm_service.credentials, "Certificate", lambda val: val)
    monkeypatch.setattr(fcm_service.firebase_admin, "initialize_app", lambda cred: fake_app)

    fake_batch = SimpleNamespace(
        success_count=1,
        failure_count=1,
        responses=[
            SimpleNamespace(success=True, exception=None),
            SimpleNamespace(success=False, exception=RuntimeError("Unregistered token")),
        ],
    )
    monkeypatch.setattr(
        fcm_service.messaging,
        "send_each_for_multicast",
        lambda msg, app=None: fake_batch,
    )

    try:
        sent = fcm_service.send_emergency_push(
            ["tok_a:1", "tok_b:2"],
            {
                "incident_id": "INC_LOG_1",
                "user_id": "STU_ALPHA",
                "visual_otp_code": "AMBER FALCON",
                "visual_otp_color": "#FFBF00",
                "nearest_haven": {"name": "24/7 Library Desk", "distance_m": 116.4},
            },
        )
        assert sent == 1
        captured = capsys.readouterr().out
        assert "1/2 succeeded (1 failed)" in captured
        assert "Unregistered token" in captured
    finally:
        fcm_service.reset_fcm_state()
