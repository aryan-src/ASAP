import hashlib
import io
import logging
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from backend import auth, db
from backend.main import app


@pytest.fixture(autouse=True)
def clean_state(monkeypatch):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "1")
    monkeypatch.delenv("ALLOWED_ORIGINS", raising=False)
    db.clear_local_mock_stores()
    db.seed_mock_defaults()
    auth.login_rate_limiter.reset()
    auth.pin_rate_limiter.reset()
    yield
    db.clear_local_mock_stores()
    auth.login_rate_limiter.reset()
    auth.pin_rate_limiter.reset()


client = TestClient(app)


def _seed_roles():
    db.upsert_user(
        campus_reg_id="STU_SEC",
        full_name="Security Student",
        role="student",
        campus_id=db.MOCK_CAMPUS_ID,
        password_hash=auth.hash_secret("stu-sec-pass"),
        real_pin_hash=auth.hash_secret("4123"),
        duress_pin_hash=auth.hash_secret("8765"),
    )
    db.upsert_user(
        campus_reg_id="GRD_SEC",
        full_name="Security Guard",
        role="guard",
        campus_id=db.MOCK_CAMPUS_ID,
        password_hash=auth.hash_secret("grd-sec-pass"),
    )
    db.upsert_user(
        campus_reg_id="ADM_SEC",
        full_name="Security Admin",
        role="admin",
        campus_id=None,
        password_hash=auth.hash_secret("adm-sec-pass"),
    )


def _login_token(user_id: str, password: str) -> str:
    resp = client.post(
        "/api/v1/auth/login",
        json={"user_id": user_id, "password": password},
    )
    assert resp.status_code == 200
    return resp.json()["access_token"]


def _trigger_and_upload_chunk(stu_token: str) -> tuple[str, str]:
    hdr = {"Authorization": f"Bearer {stu_token}"}
    inc_id = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers=hdr,
    ).json()["incident_id"]

    sample_audio = b"PRIVATE_AUDIO_BYTES_TEST"
    sha = hashlib.sha256(sample_audio).hexdigest()
    upload_resp = client.post(
        f"/api/v1/sos/{inc_id}/audio",
        files={"file": ("c1.m4a", io.BytesIO(sample_audio), "audio/mp4")},
        data={
            "chunk_index": 1,
            "sha256_hash": sha,
            "recorded_at": "2026-11-25T22:15:30Z",
        },
        headers=hdr,
    )
    assert upload_resp.status_code == 200
    body = upload_resp.json()
    assert body["storage_path"] == f"{inc_id}_chunk_1.m4a"
    assert "audio_url" not in body
    assert "/object/public/" not in upload_resp.text
    return inc_id, body["storage_path"]


def test_signed_audio_endpoint_auth_rbac_and_ttl():
    _seed_roles()
    stu_tok = _login_token("STU_SEC", "stu-sec-pass")
    grd_tok = _login_token("GRD_SEC", "grd-sec-pass")
    adm_tok = _login_token("ADM_SEC", "adm-sec-pass")

    inc_id, expected_path = _trigger_and_upload_chunk(stu_tok)

    # Unauthenticated -> 401
    assert client.get(f"/api/v1/sos/{inc_id}/audio").status_code == 401

    # Student -> 403
    assert (
        client.get(
            f"/api/v1/sos/{inc_id}/audio",
            headers={"Authorization": f"Bearer {stu_tok}"},
        ).status_code
        == 403
    )

    # Nonexistent incident -> 404
    assert (
        client.get(
            "/api/v1/sos/INC_MISSING/audio",
            headers={"Authorization": f"Bearer {grd_tok}"},
        ).status_code
        == 404
    )

    # Guard and Admin -> 200 with 10-minute (600s) signed URL and no public URLs
    for role_tok in (grd_tok, adm_tok):
        resp = client.get(
            f"/api/v1/sos/{inc_id}/audio",
            headers={"Authorization": f"Bearer {role_tok}"},
        )
        assert resp.status_code == 200
        items = resp.json()
        assert len(items) == 1
        assert items[0]["chunk_index"] == 1
        assert items[0]["storage_path"] == expected_path
        assert items[0]["expires_in"] == 600
        assert "/object/sign/" in items[0]["signed_url"]
        assert "/object/public/" not in items[0]["signed_url"]
        assert items[0]["hash_verified"] is True


def test_legacy_public_url_rows_are_normalized_and_signed(monkeypatch):
    _seed_roles()
    stu_tok = _login_token("STU_SEC", "stu-sec-pass")
    grd_tok = _login_token("GRD_SEC", "grd-sec-pass")

    inc_id = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 10.0, "longitude": 10.0},
        headers={"Authorization": f"Bearer {stu_tok}"},
    ).json()["incident_id"]

    # Simulate a pre-migration legacy row stored in local memory with public URL
    db.local_incidents_db[inc_id]["audio_evidence"].append(
        {
            "chunk_index": 2,
            "audio_url": f"https://demo.supabase.co/storage/v1/object/public/sos-audio/{inc_id}_chunk_2.m4a?",
            "sha256_hash": "a" * 64,
            "hash_verified": True,
            "recorded_at": "2026-11-25T22:16:00Z",
        }
    )

    active_resp = client.get(
        "/api/v1/sos/active",
        headers={"Authorization": f"Bearer {grd_tok}"},
    )
    assert active_resp.status_code == 200
    assert "object/public" not in active_resp.text
    clip = active_resp.json()[0]["audio_evidence"][0]
    assert clip["storage_path"] == f"{inc_id}_chunk_2.m4a"

    signed_resp = client.get(
        f"/api/v1/sos/{inc_id}/audio",
        headers={"Authorization": f"Bearer {grd_tok}"},
    )
    assert signed_resp.status_code == 200
    signed_item = signed_resp.json()[0]
    assert signed_item["storage_path"] == f"{inc_id}_chunk_2.m4a"
    assert "/object/sign/sos-audio/" in signed_item["signed_url"]
    assert "/object/public/" not in signed_item["signed_url"]

    # Also test Supabase client path with mocked storage3 create_signed_urls
    captured_calls = []

    class FakeStorageBucket:
        def create_signed_urls(self, paths, expires_in):
            captured_calls.append((list(paths), expires_in))
            return [
                {"signedURL": f"https://proj.supabase.co/storage/v1/object/sign/sos-audio/{p}?token=abc"}
                for p in paths
            ]

    class FakeTableQuery:
        def __init__(self, rows):
            self._rows = rows

        def select(self, *_args, **_kwargs):
            return self

        def eq(self, *_args, **_kwargs):
            return self

        def order(self, *_args, **_kwargs):
            return self

        def execute(self):
            return SimpleNamespace(data=self._rows)

    class FakeSupabaseClient:
        def __init__(self):
            self.storage = SimpleNamespace(from_=lambda _bucket: FakeStorageBucket())

        def table(self, name):
            assert name == "audio_evidence"
            return FakeTableQuery(
                [
                    {
                        "chunk_index": 1,
                        "storage_path": "https://proj.supabase.co/storage/v1/object/public/sos-audio/INC_X_chunk_1.m4a?",
                        "sha256_hash": "b" * 64,
                        "hash_verified": True,
                        "recorded_at": "2026-11-25T22:16:00Z",
                    }
                ]
            )

    monkeypatch.setattr(db, "get_supabase_client", lambda: FakeSupabaseClient())
    supa_chunks = db.list_incident_audio_signed_urls("INC_X")
    assert captured_calls == [(["INC_X_chunk_1.m4a"], 600)]
    assert supa_chunks[0]["storage_path"] == "INC_X_chunk_1.m4a"
    assert "/object/sign/sos-audio/INC_X_chunk_1.m4a" in supa_chunks[0]["signed_url"]


def test_tokens_and_signed_urls_are_never_logged(caplog, capsys):
    _seed_roles()
    caplog.set_level(logging.DEBUG)

    stu_tok = _login_token("STU_SEC", "stu-sec-pass")
    grd_tok = _login_token("GRD_SEC", "grd-sec-pass")
    inc_id, _ = _trigger_and_upload_chunk(stu_tok)

    signed_resp = client.get(
        f"/api/v1/sos/{inc_id}/audio",
        headers={"Authorization": f"Bearer {grd_tok}"},
    )
    assert signed_resp.status_code == 200
    signed_url = signed_resp.json()[0]["signed_url"]

    combined_output = caplog.text + "\n" + capsys.readouterr().out
    assert stu_tok not in combined_output
    assert grd_tok not in combined_output
    assert signed_url not in combined_output
    assert "mock-signed" not in combined_output


def test_cors_policy_default_same_origin_and_allowlist(monkeypatch):
    # Default (ALLOWED_ORIGINS unset): blocks cross-origin requests and never sets credentials
    monkeypatch.delenv("ALLOWED_ORIGINS", raising=False)
    preflight_default = client.options(
        "/api/v1/auth/login",
        headers={
            "Origin": "https://evil.example",
            "Access-Control-Request-Method": "POST",
        },
    )
    assert preflight_default.status_code == 400
    assert "access-control-allow-origin" not in preflight_default.headers
    assert "access-control-allow-credentials" not in preflight_default.headers

    get_default = client.get("/health", headers={"Origin": "https://evil.example"})
    assert "access-control-allow-origin" not in get_default.headers
    assert "access-control-allow-credentials" not in get_default.headers

    # Wildcard '*' in ALLOWED_ORIGINS must never enable wildcard CORS
    monkeypatch.setenv("ALLOWED_ORIGINS", "*")
    wildcard_attempt = client.get("/health", headers={"Origin": "https://evil.example"})
    assert "access-control-allow-origin" not in wildcard_attempt.headers

    # Explicit ALLOWED_ORIGINS allows listed origin with allow_credentials=False
    monkeypatch.setenv("ALLOWED_ORIGINS", "https://console.example.com, http://localhost:3000")
    allowed_resp = client.get(
        "/health", headers={"Origin": "https://console.example.com"}
    )
    assert allowed_resp.headers.get("access-control-allow-origin") == "https://console.example.com"
    assert "access-control-allow-credentials" not in allowed_resp.headers

    denied_resp = client.get("/health", headers={"Origin": "https://other.example.com"})
    assert "access-control-allow-origin" not in denied_resp.headers


def test_dashboard_security_headers_and_console_hardening():
    resp = client.get("/dashboard")
    assert resp.status_code == 200
    assert resp.headers.get("x-content-type-options") == "nosniff"
    assert resp.headers.get("x-frame-options") == "DENY"
    assert resp.headers.get("referrer-policy") == "no-referrer"

    html = resp.text
    # Auth gate, in-memory token, role restriction, logout, 401 handling, signed audio endpoint
    assert 'id="loginForm"' in html
    assert 'id="logoutBtn"' in html
    assert "/api/v1/auth/login" in html
    assert "/audio" in html
    assert "/admin-close" in html
    assert 'id="adminReviewBanner"' in html
    assert 'id="muteReviewSoundBtn"' in html
    assert "playAdminReviewAlertSound" in html
    assert "authSession.role === 'admin'" in html
    assert "res.status === 401" in html
    assert "data.role !== 'guard' && data.role !== 'admin'" in html
    assert "localStorage" not in html
    assert "sessionStorage" not in html
    assert "document.cookie" not in html
    assert "innerHTML" not in html
