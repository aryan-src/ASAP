from types import SimpleNamespace

import sentry_sdk
from sentry_sdk.transport import Transport
from fastapi import APIRouter, FastAPI
from fastapi.testclient import TestClient
from starlette.requests import Request as StarletteRequest

from backend import auth, db, observability, redis_geo
from backend.main import app, reset_readiness_cache
from backend.scripts import sentry_check


class _MemorySentryTransport(Transport):
    """In-memory Sentry transport capturing sent envelopes without network I/O."""

    def __init__(self, options=None):
        super().__init__(options)
        self.events = []

    def capture_envelope(self, envelope):
        for item in envelope:
            if item.headers.get("type") in ("event", "transaction"):
                self.events.append(item.payload.get_bytes().decode("utf-8"))

    def flush(self, timeout, callback=None):
        return True


def _assert_no_secrets_present(serialized_text: str) -> None:
    forbidden_values = [
        "secret-password-value",
        "super-secret-jwt-token",
        "9876",
        "4321",
        "fake-fcm-device-token",
        "26.784113",
        "80.992029",
        "fake-check-password-999",
        "fake-bearer-token-xyz",
        "fake-signed-secret",
        "INC_42_chunk_1.m4a",
        "RAW_AUDIO_BYTES",
    ]
    for secret in forbidden_values:
        assert secret not in serialized_text, f"Leaked sensitive value in Sentry payload: {secret}"


def test_sentry_disabled_when_dsn_empty(monkeypatch):
    monkeypatch.delenv("SENTRY_DSN", raising=False)
    assert observability.init_sentry() is False
    assert observability.is_sentry_enabled() is False
    assert sentry_check.run_sentry_check() is None

    monkeypatch.setenv("SENTRY_DSN", "   ")
    assert observability.init_sentry() is False
    assert observability.is_sentry_enabled() is False


def test_scrub_event_strips_headers_body_tokens_pins_audio_and_coords():
    raw_event = {
        "message": "Failed for pin=9876 Authorization=Bearer super-secret-jwt-token at 26.784113, 80.992029",
        "request": {
            "url": "https://api.example.com/api/v1/sos/INC_42/audio?token=fake-signed-secret&lat=26.784113",
            "query_string": "token=fake-signed-secret&pin=9876",
            "headers": {
                "Authorization": "Bearer super-secret-jwt-token",
                "Cookie": "session=secret-cookie",
                "X-Forwarded-For": "203.0.113.5",
                "Content-Type": "application/json",
            },
            "cookies": {"sid": "secret"},
            "data": {"password": "secret-password-value", "pin": "9876", "latitude": 26.784113},
        },
        "user": {
            "id": "STU_101",
            "ip_address": "203.0.113.5",
            "email": "student@example.edu",
        },
        "extra": {
            "password_hash": "$argon2id$hash",
            "real_pin": "9876",
            "duress_pin": "4321",
            "access_token": "super-secret-jwt-token",
            "fcm_token": "fake-fcm-device-token",
            "signed_url": "https://proj.supabase.co/storage/v1/object/sign/sos-audio/INC_42_chunk_1.m4a?token=fake-signed-secret",
            "storage_path": "INC_42_chunk_1.m4a",
            "audio": b"RAW_AUDIO_BYTES",
            "latitude": 26.784113,
            "longitude": 80.992029,
            "safe_context": "incident_trigger",
        },
        "breadcrumbs": {
            "values": [
                {
                    "message": "Upload clip at lat=26.784113 lon=80.992029",
                    "data": {
                        "signed_url": "https://proj.supabase.co/storage/v1/object/sign/sos-audio/c.m4a?token=abc",
                        "latitude": 26.784113,
                    },
                }
            ]
        },
    }

    scrubbed = observability.scrub_event(raw_event)
    dumped = str(scrubbed)
    _assert_no_secrets_present(dumped)

    assert scrubbed["request"]["headers"]["Authorization"] == "[Filtered]"
    assert scrubbed["request"]["headers"]["Cookie"] == "[Filtered]"
    assert scrubbed["request"]["headers"]["X-Forwarded-For"] == "[Filtered]"
    assert scrubbed["request"]["headers"]["Content-Type"] == "application/json"
    assert scrubbed["request"]["data"] == "[Filtered]"
    assert scrubbed["request"]["cookies"] == "[Filtered]"
    assert "ip_address" not in scrubbed["user"]
    assert "email" not in scrubbed["user"]
    assert scrubbed["extra"]["safe_context"] == "incident_trigger"
    assert scrubbed["extra"]["latitude"] == "[Filtered]"
    assert scrubbed["extra"]["fcm_token"] == "[Filtered]"
    assert scrubbed["extra"]["storage_path"] == "[Filtered]"


def test_sentry_fastapi_error_and_sentry_check_scrub_before_transport(monkeypatch):
    monkeypatch.setenv("SENTRY_ENVIRONMENT", "staging")
    monkeypatch.setenv("SENTRY_RELEASE", "test-sha-123")
    monkeypatch.setenv("SENTRY_TRACES_SAMPLE_RATE", "0.0")

    transport = _MemorySentryTransport()
    assert observability.init_sentry(
        dsn_override="https://public@example.ingest.sentry.io/1",
        transport=transport,
    )
    assert observability.is_sentry_enabled() is True

    test_app = FastAPI()
    router = APIRouter()

    @router.post("/boom")
    async def trigger_boom(payload: dict):
        raise RuntimeError(
            "Simulated failure for password=secret-password-value "
            "lat=26.784113, lon=80.992029"
        )

    test_app.include_router(router)
    err_client = TestClient(test_app, raise_server_exceptions=False)

    resp = err_client.post(
        "/boom?token=fake-signed-secret",
        headers={
            "Authorization": "Bearer super-secret-jwt-token",
            "X-Forwarded-For": "198.51.100.12",
        },
        json={
            "password": "secret-password-value",
            "pin": "9876",
            "latitude": 26.784113,
            "longitude": 80.992029,
        },
    )
    assert resp.status_code == 500
    sentry_sdk.flush(timeout=2.0)
    assert len(transport.events) == 1
    captured_payload = transport.events[0]
    _assert_no_secrets_present(captured_payload)
    assert '"environment":"staging"' in captured_payload
    assert '"release":"test-sha-123"' in captured_payload

    # Now verify backend.scripts.sentry_check using mock transport
    check_transport = _MemorySentryTransport()
    scrubbed_check = sentry_check.run_sentry_check(
        dsn_override="https://public@example.ingest.sentry.io/1",
        transport=check_transport,
    )
    assert scrubbed_check is not None
    assert len(check_transport.events) == 1
    _assert_no_secrets_present(check_transport.events[0])
    assert scrubbed_check["extra"]["password"] == "[Filtered]"
    assert scrubbed_check["extra"]["pin"] == "[Filtered]"
    assert scrubbed_check["extra"]["latitude"] == "[Filtered]"
    assert scrubbed_check["extra"]["longitude"] == "[Filtered]"
    assert scrubbed_check["extra"]["signed_url"] == "[Filtered]"

    # Reset Sentry back to disabled after test
    assert observability.init_sentry(dsn_override="") is False


def test_health_and_readiness_endpoints_with_10s_cache(monkeypatch):
    client = TestClient(app)

    # /health makes zero DB or Redis calls even in real mode with Supabase absent
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "0")
    db_calls = []
    redis_calls = []
    monkeypatch.setattr(
        db,
        "check_supabase_ready",
        lambda: db_calls.append(1) or "ok",
    )
    monkeypatch.setattr(
        redis_geo,
        "check_redis_ready",
        lambda: redis_calls.append(1) or "ok",
    )

    health_resp = client.get("/health")
    assert health_resp.status_code == 200
    assert health_resp.json() == {"status": "ASAP backend alive"}
    assert db_calls == []
    assert redis_calls == []

    # /health/ready hits DB & Redis once and caches result for 10 seconds
    reset_readiness_cache()
    r1 = client.get("/health/ready")
    assert r1.status_code == 200
    assert r1.json() == {
        "status": "ready",
        "checks": {"database": "ok", "redis": "ok"},
    }
    assert len(db_calls) == 1
    assert len(redis_calls) == 1

    r2 = client.get("/health/ready")
    assert r2.status_code == 200
    assert len(db_calls) == 1  # served from 10s cache
    assert len(redis_calls) == 1

    # When DB is unavailable in real mode (cache cleared), return 503 degraded without exception details
    reset_readiness_cache()
    monkeypatch.setattr(db, "check_supabase_ready", lambda: "unavailable")
    degraded = client.get("/health/ready")
    assert degraded.status_code == 503
    assert degraded.json() == {
        "status": "degraded",
        "checks": {"database": "unavailable", "redis": "ok"},
    }

    # DB ok + Redis fallback (not configured) still returns 200 ready
    reset_readiness_cache()
    monkeypatch.setattr(db, "check_supabase_ready", lambda: "ok")
    monkeypatch.setattr(redis_geo, "check_redis_ready", lambda: "fallback")
    fallback_ok = client.get("/health/ready")
    assert fallback_ok.status_code == 200
    assert fallback_ok.json()["status"] == "ready"

    # Configured Redis failing -> 503 degraded
    reset_readiness_cache()
    monkeypatch.setattr(redis_geo, "check_redis_ready", lambda: "unavailable")
    redis_down = client.get("/health/ready")
    assert redis_down.status_code == 503
    assert redis_down.json()["status"] == "degraded"

    # Restore mock mode cleanly and reset cache
    reset_readiness_cache()
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "1")


def test_no_deliberate_crash_debug_endpoints():
    client = TestClient(app)
    for path in ("/sentry-debug", "/debug-sentry", "/crash", "/api/v1/debug/crash"):
        assert client.get(path).status_code == 404


def test_extract_client_ip_proxy_headers_safety():
    def _make_request(xff: str | None, peer_host: str = "127.0.0.1") -> StarletteRequest:
        headers = []
        if xff is not None:
            headers.append((b"x-forwarded-for", xff.encode("latin-1")))
        scope = {
            "type": "http",
            "method": "POST",
            "path": "/api/v1/auth/login",
            "headers": headers,
            "client": (peer_host, 54321),
        }
        return StarletteRequest(scope)

    # Reads rightmost valid IP appended by proxy even when leftmost client value is spoofed
    assert (
        auth.extract_client_ip(_make_request("10.0.0.1, 198.51.100.77"))
        == "198.51.100.77"
    )
    # Handles optional IPv4 :port and bracketed IPv6 :port safely
    assert (
        auth.extract_client_ip(_make_request("192.0.2.1, 203.0.113.42:8443"))
        == "203.0.113.42"
    )
    assert (
        auth.extract_client_ip(_make_request("[2001:db8::1]:443"))
        == "2001:db8::1"
    )
    # Skips invalid trailing garbage and falls back safely
    assert auth.extract_client_ip(_make_request("not-an-ip", peer_host="127.0.0.9")) == "127.0.0.9"
    assert auth.extract_client_ip(_make_request(None, peer_host="127.0.0.2")) == "127.0.0.2"
