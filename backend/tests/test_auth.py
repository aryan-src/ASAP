import hashlib
import io
from datetime import datetime, timedelta, timezone

import jwt
import pytest
from fastapi.testclient import TestClient

from backend import auth, db
from backend.main import app
from backend.scripts import seed_users


@pytest.fixture(autouse=True)
def clean_state(monkeypatch):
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


def _provision_users():
    db.upsert_user(
        campus_reg_id="STU_A",
        full_name="Student A",
        role="student",
        campus_id=db.MOCK_CAMPUS_ID,
        password_hash=auth.hash_secret("pass-stu-a"),
        real_pin_hash=auth.hash_secret("3141"),
        duress_pin_hash=auth.hash_secret("8642"),
    )
    db.upsert_user(
        campus_reg_id="STU_B",
        full_name="Student B",
        role="student",
        campus_id=db.MOCK_CAMPUS_ID,
        password_hash=auth.hash_secret("pass-stu-b"),
        real_pin_hash=auth.hash_secret("2718"),
        duress_pin_hash=auth.hash_secret("9512"),
    )
    db.upsert_user(
        campus_reg_id="GRD_A",
        full_name="Guard A",
        role="guard",
        campus_id=db.MOCK_CAMPUS_ID,
        password_hash=auth.hash_secret("pass-grd-a"),
    )
    db.upsert_user(
        campus_reg_id="GRD_B",
        full_name="Guard B",
        role="guard",
        campus_id=db.MOCK_CAMPUS_ID,
        password_hash=auth.hash_secret("pass-grd-b"),
    )
    db.upsert_user(
        campus_reg_id="ADM_A",
        full_name="Admin A",
        role="admin",
        campus_id=None,
        password_hash=auth.hash_secret("pass-adm-a"),
    )


def _auth_header(user_id: str, password: str) -> dict[str, str]:
    resp = client.post(
        "/api/v1/auth/login",
        json={"user_id": user_id, "password": password},
    )
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


def test_missing_token_returns_401_everywhere():
    _provision_users()
    stu_hdr = _auth_header("STU_A", "pass-stu-a")
    inc_id = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]

    sample_audio = b"AUDIO_BYTES"
    audio_hash = hashlib.sha256(sample_audio).hexdigest()

    assert (
        client.post(
            "/api/v1/sos/trigger",
            json={"latitude": 10.0, "longitude": 10.0},
        ).status_code
        == 401
    )
    assert (
        client.post(
            f"/api/v1/sos/{inc_id}/audio",
            files={"file": ("c.m4a", io.BytesIO(sample_audio), "audio/mp4")},
            data={
                "chunk_index": 1,
                "sha256_hash": audio_hash,
                "recorded_at": "2026-11-25T22:15:30Z",
            },
        ).status_code
        == 401
    )
    assert (
        client.post(f"/api/v1/sos/{inc_id}/cancel", json={"pin": "3141"}).status_code
        == 401
    )
    assert client.get("/api/v1/sos/active").status_code == 401
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"campus_reg_id": "GRD_A", "fcm_token": "tok"},
        ).status_code
        == 401
    )
    assert client.delete("/api/v1/users/fcm-token").status_code == 401
    assert client.get("/api/v1/sanctuaries").status_code == 401


def test_expired_and_tampered_tokens_return_401():
    secret = auth.get_jwt_secret()
    now = datetime.now(timezone.utc)

    expired_token = jwt.encode(
        {
            "sub": "GRD_A",
            "role": "guard",
            "iat": int((now - timedelta(hours=13)).timestamp()),
            "exp": int((now - timedelta(hours=1)).timestamp()),
        },
        secret,
        algorithm="HS256",
    )
    tampered_token = jwt.encode(
        {
            "sub": "GRD_A",
            "role": "guard",
            "iat": int(now.timestamp()),
            "exp": int((now + timedelta(hours=12)).timestamp()),
        },
        "wrong-secret-key-that-is-also-over-32-chars",
        algorithm="HS256",
    )

    assert (
        client.get(
            "/api/v1/sos/active",
            headers={"Authorization": f"Bearer {expired_token}"},
        ).status_code
        == 401
    )
    assert (
        client.get(
            "/api/v1/sos/active",
            headers={"Authorization": f"Bearer {tampered_token}"},
        ).status_code
        == 401
    )
    assert (
        client.get(
            "/api/v1/sanctuaries",
            headers={"Authorization": "Bearer not.a.jwt"},
        ).status_code
        == 401
    )


def test_jwt_claims_and_role_based_expiry(monkeypatch):
    _provision_users()
    monkeypatch.delenv("STUDENT_TOKEN_TTL_HOURS", raising=False)
    resp = client.post(
        "/api/v1/auth/login",
        json={"user_id": "STU_A", "password": "pass-stu-a"},
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["role"] == "student"
    assert body["user_id"] == "STU_A"
    assert body["campus_id"] == db.MOCK_CAMPUS_ID

    claims = auth.decode_access_token(body["access_token"])
    assert claims["sub"] == "STU_A"
    assert claims["role"] == "student"
    assert claims["campus_id"] == db.MOCK_CAMPUS_ID
    assert claims["exp"] - claims["iat"] == 336 * 3600

    # Custom STUDENT_TOKEN_TTL_HOURS overrides student expiry while keeping guard/admin at 12h
    monkeypatch.setenv("STUDENT_TOKEN_TTL_HOURS", "48")
    stu_custom = client.post(
        "/api/v1/auth/login",
        json={"user_id": "STU_A", "password": "pass-stu-a"},
    ).json()["access_token"]
    assert auth.decode_access_token(stu_custom)["exp"] - auth.decode_access_token(stu_custom)["iat"] == 48 * 3600

    for uid, pw in (("GRD_A", "pass-grd-a"), ("ADM_A", "pass-adm-a")):
        tok = client.post(
            "/api/v1/auth/login",
            json={"user_id": uid, "password": pw},
        ).json()["access_token"]
        dec = auth.decode_access_token(tok)
        assert dec["exp"] - dec["iat"] == 12 * 3600


def test_rbac_student_forbidden_on_guard_admin_and_vice_versa():
    _provision_users()
    stu_hdr = _auth_header("STU_A", "pass-stu-a")
    grd_hdr = _auth_header("GRD_A", "pass-grd-a")
    adm_hdr = _auth_header("ADM_A", "pass-adm-a")

    inc_id = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    ).json()["incident_id"]

    # Student gets 403 on guard/admin endpoints
    assert client.get("/api/v1/sos/active", headers=stu_hdr).status_code == 403
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"campus_reg_id": "STU_A", "fcm_token": "tok"},
            headers=stu_hdr,
        ).status_code
        == 403
    )
    assert (
        client.delete("/api/v1/users/fcm-token", headers=stu_hdr).status_code
        == 403
    )

    # Guard AND Admin get 403 on student-only endpoints (trigger, audio, cancel)
    sample_audio = b"AUDIO_BYTES"
    audio_hash = hashlib.sha256(sample_audio).hexdigest()
    for role_hdr in (grd_hdr, adm_hdr):
        assert (
            client.post(
                "/api/v1/sos/trigger",
                json={"latitude": 10.0, "longitude": 10.0},
                headers=role_hdr,
            ).status_code
            == 403
        )
        assert (
            client.post(
                f"/api/v1/sos/{inc_id}/audio",
                files={"file": ("c.m4a", io.BytesIO(sample_audio), "audio/mp4")},
                data={
                    "chunk_index": 1,
                    "sha256_hash": audio_hash,
                    "recorded_at": "2026-11-25T22:15:30Z",
                },
                headers=role_hdr,
            ).status_code
            == 403
        )
        assert (
            client.post(
                f"/api/v1/sos/{inc_id}/cancel",
                json={"pin": "3141"},
                headers=role_hdr,
            ).status_code
            == 403
        )

    # All three authenticated roles can fetch sanctuaries
    for role_hdr in (stu_hdr, grd_hdr, adm_hdr):
        assert client.get("/api/v1/sanctuaries", headers=role_hdr).status_code == 200

    # Both guard and admin can list active incidents
    assert len(client.get("/api/v1/sos/active", headers=grd_hdr).json()) == 1
    assert len(client.get("/api/v1/sos/active", headers=adm_hdr).json()) == 1


def test_student_cannot_act_on_another_students_incident_or_spoof_user_id():
    _provision_users()
    stu_a_hdr = _auth_header("STU_A", "pass-stu-a")
    stu_b_hdr = _auth_header("STU_B", "pass-stu-b")

    # Spoofing user_id on trigger fails with 403
    assert (
        client.post(
            "/api/v1/sos/trigger",
            json={"user_id": "STU_B", "latitude": 10.0, "longitude": 10.0},
            headers=stu_a_hdr,
        ).status_code
        == 403
    )

    inc_a = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_a_hdr,
    ).json()["incident_id"]

    # Student B cannot upload audio to Student A's incident
    sample_audio = b"HIJACK_AUDIO"
    audio_hash = hashlib.sha256(sample_audio).hexdigest()
    assert (
        client.post(
            f"/api/v1/sos/{inc_a}/audio",
            files={"file": ("c.m4a", io.BytesIO(sample_audio), "audio/mp4")},
            data={
                "chunk_index": 1,
                "sha256_hash": audio_hash,
                "recorded_at": "2026-11-25T22:15:30Z",
            },
            headers=stu_b_hdr,
        ).status_code
        == 403
    )

    # Student B cannot cancel Student A's incident
    assert (
        client.post(
            f"/api/v1/sos/{inc_a}/cancel",
            json={"pin": "2718"},
            headers=stu_b_hdr,
        ).status_code
        == 403
    )

    # Student A cannot pass mismatched user_id when cancelling own incident
    assert (
        client.post(
            f"/api/v1/sos/{inc_a}/cancel",
            json={"user_id": "STU_B", "pin": "3141"},
            headers=stu_a_hdr,
        ).status_code
        == 403
    )


def test_guard_vs_admin_fcm_registration_rules():
    _provision_users()
    grd_a_hdr = _auth_header("GRD_A", "pass-grd-a")
    adm_hdr = _auth_header("ADM_A", "pass-adm-a")

    # Guard cannot register another guard's token
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"campus_reg_id": "GRD_B", "fcm_token": "hijack-tok"},
            headers=grd_a_hdr,
        ).status_code
        == 403
    )

    # Guard can register own token (even when omitting campus_reg_id)
    ok = client.post(
        "/api/v1/users/fcm-token",
        json={"fcm_token": "grd-a-tok"},
        headers=grd_a_hdr,
    )
    assert ok.status_code == 200
    assert ok.json()["campus_reg_id"] == "GRD_A"

    # Admin can register token for any existing user, 404 for nonexistent user
    adm_ok = client.post(
        "/api/v1/users/fcm-token",
        json={"campus_reg_id": "GRD_B", "fcm_token": "grd-b-tok"},
        headers=adm_hdr,
    )
    assert adm_ok.status_code == 200
    assert adm_ok.json()["campus_reg_id"] == "GRD_B"
    assert adm_ok.json()["role"] == "guard"

    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"campus_reg_id": "NO_SUCH_USER", "fcm_token": "tok"},
            headers=adm_hdr,
        ).status_code
        == 404
    )

    # Guard cannot unregister another guard's token (403)
    assert (
        client.delete(
            "/api/v1/users/fcm-token?campus_reg_id=GRD_B",
            headers=grd_a_hdr,
        ).status_code
        == 403
    )

    # Guard can unregister own token cleanly (and call is idempotent)
    unreg_self = client.delete("/api/v1/users/fcm-token", headers=grd_a_hdr)
    assert unreg_self.status_code == 200
    assert unreg_self.json() == {
        "status": "unregistered",
        "campus_reg_id": "GRD_A",
        "role": "guard",
    }
    assert db.get_user_by_reg_id("GRD_A")["fcm_token"] is None
    assert client.delete("/api/v1/users/fcm-token", headers=grd_a_hdr).status_code == 200

    # Admin can unregister any existing user's token; 404 if missing; 400 on blank id
    unreg_adm = client.delete(
        "/api/v1/users/fcm-token?campus_reg_id=GRD_B",
        headers=adm_hdr,
    )
    assert unreg_adm.status_code == 200
    assert unreg_adm.json()["campus_reg_id"] == "GRD_B"
    assert db.get_user_by_reg_id("GRD_B")["fcm_token"] is None
    assert (
        client.delete(
            "/api/v1/users/fcm-token?campus_reg_id=NO_SUCH_USER",
            headers=adm_hdr,
        ).status_code
        == 404
    )
    assert (
        client.delete(
            "/api/v1/users/fcm-token?campus_reg_id=",
            headers=adm_hdr,
        ).status_code
        == 400
    )


def test_wrong_password_generic_401_and_rate_limiting(monkeypatch):
    _provision_users()
    monkeypatch.delenv("LOGIN_IP_LIMIT", raising=False)
    assert auth.get_login_ip_limit() == 100

    # Unknown user vs wrong password produce identical 401
    r_unknown = client.post(
        "/api/v1/auth/login",
        json={"user_id": "UNKNOWN_USER", "password": "wrong"},
    )
    r_wrong = client.post(
        "/api/v1/auth/login",
        json={"user_id": "STU_A", "password": "wrong"},
    )
    assert r_unknown.status_code == 401
    assert r_wrong.status_code == 401
    assert r_unknown.json() == r_wrong.json()

    # Strict user_id limit: 5 failed attempts in 10 min; 6th returns 429 even if leftmost XFF changes
    # (1 failure already recorded for STU_A above)
    for i in range(4):
        resp = client.post(
            "/api/v1/auth/login",
            json={"user_id": "STU_A", "password": "wrong"},
            headers={"X-Forwarded-For": f"10.0.0.{i + 1}, 203.0.113.{i + 10}"},
        )
        assert resp.status_code == 401

    locked = client.post(
        "/api/v1/auth/login",
        json={"user_id": "STU_A", "password": "pass-stu-a"},
        headers={"X-Forwarded-For": "198.51.100.77, 203.0.113.99"},
    )
    assert locked.status_code == 429

    # Configurable per-IP limit via LOGIN_IP_LIMIT (default 100) across different users
    auth.login_rate_limiter.reset()
    monkeypatch.setenv("LOGIN_IP_LIMIT", "12")
    assert auth.get_login_ip_limit() == 12
    for i in range(12):
        resp = client.post(
            "/api/v1/auth/login",
            json={"user_id": f"PROBE_{i}", "password": "wrong"},
            # Spoofed leftmost IP changes each request, rightmost real IP stays constant
            headers={"X-Forwarded-For": f"192.0.2.{i + 1}, 198.51.100.50"},
        )
        assert resp.status_code == 401

    ip_blocked = client.post(
        "/api/v1/auth/login",
        json={"user_id": "STU_B", "password": "pass-stu-b"},
        headers={"X-Forwarded-For": "192.0.2.250, 198.51.100.50"},
    )
    assert ip_blocked.status_code == 429

    # Confirm default 100 limit blocks on the 101st attempt when LOGIN_IP_LIMIT is unset
    monkeypatch.delenv("LOGIN_IP_LIMIT", raising=False)
    auth.login_rate_limiter.reset()
    for i in range(100):
        allowed, _ = auth.login_rate_limiter.check_allowed(f"USER_{i}", "198.51.100.60", now=1000.0)
        assert allowed is True
        auth.login_rate_limiter.record_failure(f"USER_{i}", "198.51.100.60", now=1000.0)
    allowed_101, _ = auth.login_rate_limiter.check_allowed("USER_100", "198.51.100.60", now=1001.0)
    assert allowed_101 is False


def test_hashes_stored_and_never_leaked_in_responses():
    _provision_users()
    stored = db.get_user_by_reg_id("STU_A")
    assert stored is not None
    assert stored["password_hash"].startswith("$argon2id$")
    assert stored["real_pin_hash"].startswith("$argon2id$")
    assert stored["duress_pin_hash"].startswith("$argon2id$")
    assert "pass-stu-a" not in stored["password_hash"]
    assert "3141" not in stored["real_pin_hash"]
    assert "8642" not in stored["duress_pin_hash"]
    assert "real_pin" not in stored and "duress_pin" not in stored

    # Verify default hardcoded PINs 1234 / 9999 are rejected
    assert auth.verify_student_pin(stored, "1234") is None
    assert auth.verify_student_pin(stored, "9999") is None

    login_resp = client.post(
        "/api/v1/auth/login",
        json={"user_id": "STU_A", "password": "pass-stu-a"},
    )
    stu_hdr = {"Authorization": f"Bearer {login_resp.json()['access_token']}"}
    grd_hdr = _auth_header("GRD_A", "pass-grd-a")

    trig_resp = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_hdr,
    )
    active_resp = client.get("/api/v1/sos/active", headers=grd_hdr)

    for resp_text in (login_resp.text, trig_resp.text, active_resp.text):
        for forbidden in (
            "password_hash",
            "real_pin_hash",
            "duress_pin_hash",
            "pass-stu-a",
            "3141",
            "8642",
        ):
            assert forbidden not in resp_text


def test_jwt_secret_enforced_when_not_in_mock_mode(monkeypatch):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "0")
    monkeypatch.delenv("JWT_SECRET", raising=False)
    with pytest.raises(RuntimeError):
        auth.get_jwt_secret()

    with pytest.raises(RuntimeError):
        with TestClient(app):
            pass

    monkeypatch.setenv("JWT_SECRET", "too-short-31-chars-123456789012")
    with pytest.raises(RuntimeError):
        auth.get_jwt_secret()

    with pytest.raises(RuntimeError):
        with TestClient(app):
            pass

    monkeypatch.setenv("JWT_SECRET", "valid-secret-that-is-32-chars-ok")
    assert len(auth.get_jwt_secret()) == 32


def test_verify_pin_endpoint_and_shared_pin_rate_limit():
    _provision_users()
    stu_a_hdr = _auth_header("STU_A", "pass-stu-a")
    stu_b_hdr = _auth_header("STU_B", "pass-stu-b")
    grd_hdr = _auth_header("GRD_A", "pass-grd-a")
    adm_hdr = _auth_header("ADM_A", "pass-adm-a")

    # Requires authentication & student role only
    assert client.post("/api/v1/auth/verify-pin", json={"pin": "3141"}).status_code == 401
    assert client.post("/api/v1/auth/verify-pin", json={"pin": "3141"}, headers=grd_hdr).status_code == 403
    assert client.post("/api/v1/auth/verify-pin", json={"pin": "3141"}, headers=adm_hdr).status_code == 403

    # Real PIN vs Duress PIN vs Wrong PIN
    real_resp = client.post("/api/v1/auth/verify-pin", json={"pin": "3141"}, headers=stu_a_hdr)
    assert real_resp.status_code == 200
    assert real_resp.json() == {"action": "STOP_ALL"}

    duress_resp = client.post("/api/v1/auth/verify-pin", json={"pin": "8642"}, headers=stu_a_hdr)
    assert duress_resp.status_code == 200
    assert duress_resp.json() == {"action": "FAKE_CANCEL_CONTINUE_SILENTLY"}

    wrong_resp = client.post("/api/v1/auth/verify-pin", json={"pin": "0000"}, headers=stu_a_hdr)
    assert wrong_resp.status_code == 403
    assert wrong_resp.json() == {"detail": "Invalid PIN"}

    # Success resets failure counter before limit
    assert (
        client.post("/api/v1/auth/verify-pin", json={"pin": "3141"}, headers=stu_a_hdr).status_code
        == 200
    )

    # Shared limiter across verify-pin and cancel: 5 wrong attempts -> 6th blocked with 429 even for valid PIN
    inc_id = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=stu_a_hdr,
    ).json()["incident_id"]

    for idx in range(3):
        r = client.post("/api/v1/auth/verify-pin", json={"pin": f"900{idx}"}, headers=stu_a_hdr)
        assert r.status_code == 403
        assert r.json() == {"detail": "Invalid PIN"}

    for idx in range(2):
        r = client.post(
            f"/api/v1/sos/{inc_id}/cancel",
            json={"pin": f"800{idx}"},
            headers=stu_a_hdr,
        )
        assert r.status_code == 403
        assert r.json() == {"detail": "Invalid PIN"}

    locked_verify = client.post("/api/v1/auth/verify-pin", json={"pin": "3141"}, headers=stu_a_hdr)
    assert locked_verify.status_code == 429
    assert "Retry-After" in locked_verify.headers

    locked_cancel_real = client.post(
        f"/api/v1/sos/{inc_id}/cancel", json={"pin": "3141"}, headers=stu_a_hdr
    )
    assert locked_cancel_real.status_code == 429

    locked_cancel_duress = client.post(
        f"/api/v1/sos/{inc_id}/cancel", json={"pin": "8642"}, headers=stu_a_hdr
    )
    assert locked_cancel_duress.status_code == 429

    # Different student stays unaffected
    assert (
        client.post("/api/v1/auth/verify-pin", json={"pin": "2718"}, headers=stu_b_hdr).status_code
        == 200
    )


def test_seed_users_provisions_expected_accounts_with_hashes(monkeypatch):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "0")
    monkeypatch.setenv("SEED_CAMPUS_ID", "fixture_campus")
    monkeypatch.delenv("SEED_ADMIN_CAMPUS_ID", raising=False)
    monkeypatch.setattr(seed_users, "load_backend_env", lambda: None)
    monkeypatch.setattr(db, "get_supabase_client", lambda: object())
    monkeypatch.setattr(
        db,
        "get_campus",
        lambda cid: {
            "id": cid,
            "name": "Fixture Campus",
            "center_lat": 15.0,
            "center_lon": 25.0,
            "radius_m": 500.0,
            "min_radius_m": 0.0,
            "is_active": True,
        }
        if cid == "fixture_campus"
        else None,
    )
    monkeypatch.setattr(
        db,
        "get_sanctuaries_map",
        lambda campus_id=None, active_only=True: {
            "FIX_01": {
                "id": "FIX_01",
                "campus_id": campus_id,
                "name": "Fixture Gate",
                "type": "security_post",
                "latitude": 15.001,
                "longitude": 25.001,
                "contact_phone": "+000000000001",
                "is_active": True,
            }
        },
    )

    seeded = {}

    def fake_upsert_user(
        campus_reg_id,
        full_name,
        role,
        password_hash,
        campus_id=None,
        real_pin_hash=None,
        duress_pin_hash=None,
        offline_pin_bundle=None,
    ):
        seeded[campus_reg_id] = {
            "campus_reg_id": campus_reg_id,
            "full_name": full_name,
            "role": role,
            "campus_id": campus_id,
            "password_hash": password_hash,
            "real_pin_hash": real_pin_hash,
            "duress_pin_hash": duress_pin_hash,
            "offline_pin_bundle": offline_pin_bundle,
        }
        return seeded[campus_reg_id]

    monkeypatch.setattr(db, "upsert_user", fake_upsert_user)
    monkeypatch.setenv("SEED_ADMIN_PASSWORD", "env-admin-pass-123")
    for var in (
        "SEED_GRD_01_PASSWORD",
        "SEED_GRD_02_PASSWORD",
        "SEED_GRD_03_PASSWORD",
        "SEED_STU_101_PASSWORD",
        "SEED_STU_101_REAL_PIN",
        "SEED_STU_101_DURESS_PIN",
        "SEED_STU_102_PASSWORD",
        "SEED_STU_102_REAL_PIN",
        "SEED_STU_102_DURESS_PIN",
    ):
        monkeypatch.delenv(var, raising=False)

    generated = seed_users.seed_users()

    assert set(seeded.keys()) == {
        "ADM_01",
        "GRD_01",
        "GRD_02",
        "GRD_03",
        "STU_101",
        "STU_102",
    }
    assert seeded["ADM_01"]["role"] == "admin"
    assert seeded["ADM_01"]["campus_id"] is None
    assert seeded["GRD_01"]["campus_id"] == "fixture_campus"
    assert seeded["STU_101"]["campus_id"] == "fixture_campus"
    assert auth.verify_secret(seeded["ADM_01"]["password_hash"], "env-admin-pass-123")
    assert seeded["STU_101"]["real_pin_hash"].startswith("$argon2id$")
    assert seeded["STU_101"]["duress_pin_hash"].startswith("$argon2id$")
    assert seeded["GRD_01"]["real_pin_hash"] is None

    # ADM_01 password came from env so it must NOT be printed in generated secrets
    gen_by_id = {entry["user_id"]: entry for entry in generated}
    assert "ADM_01" not in gen_by_id
    assert "password" in gen_by_id["GRD_01"]
    assert "real_pin" in gen_by_id["STU_101"]
    assert "duress_pin" in gen_by_id["STU_101"]
    assert gen_by_id["STU_101"]["real_pin"] != gen_by_id["STU_101"]["duress_pin"]


def test_student_fcm_token_registration_and_isolation():
    _provision_users()
    stu_a_hdr = _auth_header("STU_A", "pass-stu-a")
    stu_b_hdr = _auth_header("STU_B", "pass-stu-b")
    grd_a_hdr = _auth_header("GRD_A", "pass-grd-a")
    adm_a_hdr = _auth_header("ADM_A", "pass-adm-a")

    # Unauthenticated calls fail 401
    assert (
        client.post(
            "/api/v1/student/fcm-token",
            json={"campus_reg_id": "STU_A", "fcm_token": "fid-a"},
        ).status_code
        == 401
    )
    assert client.delete("/api/v1/student/fcm-token").status_code == 401

    # Guards and admins cannot use student FCM endpoint; students still cannot use guard endpoint
    for bad_hdr in (grd_a_hdr, adm_a_hdr):
        assert (
            client.post(
                "/api/v1/student/fcm-token",
                json={"fcm_token": "fid-bad"},
                headers=bad_hdr,
            ).status_code
            == 403
        )
        assert client.delete("/api/v1/student/fcm-token", headers=bad_hdr).status_code == 403
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"campus_reg_id": "STU_A", "fcm_token": "fid-a", "role": "student"},
            headers=stu_a_hdr,
        ).status_code
        == 403
    )

    # Students cannot register/unregister another student's ID, empty ID, or wrong role
    assert (
        client.post(
            "/api/v1/student/fcm-token",
            json={"campus_reg_id": "STU_B", "fcm_token": "fid-a", "role": "student"},
            headers=stu_a_hdr,
        ).status_code
        == 403
    )
    assert (
        client.post(
            "/api/v1/student/fcm-token",
            json={"campus_reg_id": "STU_A", "fcm_token": "fid-a", "role": "guard"},
            headers=stu_a_hdr,
        ).status_code
        == 403
    )
    assert (
        client.delete(
            "/api/v1/student/fcm-token?campus_reg_id=",
            headers=stu_a_hdr,
        ).status_code
        == 400
    )
    assert (
        client.delete(
            "/api/v1/student/fcm-token?campus_reg_id=STU_B",
            headers=stu_a_hdr,
        ).status_code
        == 403
    )

    # Student registration saves FID and never leaks into guard responder tokens
    reg_a = client.post(
        "/api/v1/student/fcm-token",
        json={"campus_reg_id": "STU_A", "fcm_token": "fid-shared-device", "role": "student"},
        headers=stu_a_hdr,
    )
    assert reg_a.status_code == 200
    assert reg_a.json() == {
        "status": "registered",
        "campus_reg_id": "STU_A",
        "role": "student",
    }
    assert db.get_user_fcm_tokens(["STU_A"]) == ["fid-shared-device"]
    assert "fid-shared-device" not in db.get_responder_fcm_tokens(db.MOCK_CAMPUS_ID)

    # Same device logged into STU_B moves ownership cleanly from STU_A -> STU_B
    reg_b = client.post(
        "/api/v1/student/fcm-token",
        json={"fcm_token": "fid-shared-device", "role": "student"},
        headers=stu_b_hdr,
    )
    assert reg_b.status_code == 200
    assert db.get_user_fcm_tokens(["STU_A"]) == []
    assert db.get_user_fcm_tokens(["STU_B"]) == ["fid-shared-device"]

    # Unregister removes STU_B's token cleanly
    del_b = client.delete("/api/v1/student/fcm-token", headers=stu_b_hdr)
    assert del_b.status_code == 200
    assert del_b.json()["status"] == "unregistered"
    assert db.get_user_fcm_tokens(["STU_B"]) == []
