from pathlib import Path
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from backend import auth, db, fcm_service, redis_geo
from backend.main import app
from backend.tests.test_api import create_test_user, login_headers


@pytest.fixture(autouse=True)
def clean_location_state(monkeypatch):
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


def _student_and_guard_headers():
    create_test_user(
        "STU_LOC",
        "student",
        "stu-loc-pass!",
        full_name="Location Student",
        real_pin="4821",
        duress_pin="7395",
    )
    create_test_user(
        "GRD_LOC",
        "guard",
        "grd-loc-pass!",
        full_name="Location Guard",
    )
    return (
        login_headers(client, "STU_LOC", "stu-loc-pass!"),
        login_headers(client, "GRD_LOC", "grd-loc-pass!"),
    )


@pytest.mark.parametrize(
    "bad_payload",
    [
        {"latitude": 0.0, "longitude": 0.0},
        {"latitude": 0.0, "longitude": 0.0, "location_source": "live"},
        {"latitude": 91.0, "longitude": 10.0},
        {"latitude": -91.0, "longitude": 10.0},
        {"latitude": 10.0, "longitude": 181.0},
        {"latitude": 10.0, "longitude": -181.0},
        {"latitude": 10.0},
        {"longitude": 10.0},
        {"latitude": 10.0, "longitude": 10.0, "location_source": "unavailable"},
        {"location_source": "live"},
        {"location_source": "last_known"},
        {"latitude": 10.0, "longitude": 10.0, "location_age_seconds": -1},
        {"latitude": 10.0, "longitude": 10.0, "location_accuracy_m": -5.0},
        {"latitude": 10.0, "longitude": 10.0, "location_source": "fake_gps"},
    ],
)
def test_sos_rejects_null_island_invalid_ranges_and_mismatched_location_meta(bad_payload):
    stu_headers, _ = _student_and_guard_headers()
    resp = client.post("/api/v1/sos/trigger", json=bad_payload, headers=stu_headers)
    assert resp.status_code == 422


def test_equator_or_prime_meridian_single_zero_allowed():
    stu_headers, _ = _student_and_guard_headers()
    resp = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 0.0, "longitude": 36.8219, "location_source": "live", "location_age_seconds": 0},
        headers=stu_headers,
    )
    assert resp.status_code == 201
    assert resp.json()["location_status"] == "live"


def test_server_staleness_classification_and_unavailable_sos(monkeypatch):
    stu_headers, grd_headers = _student_and_guard_headers()

    geo_calls = []
    real_find = redis_geo.find_nearby_sanctuaries_redis

    def spy_find(*args, **kwargs):
        geo_calls.append((kwargs.get("lat"), kwargs.get("lon")))
        return real_find(*args, **kwargs)

    monkeypatch.setattr(redis_geo, "find_nearby_sanctuaries_redis", spy_find)

    # 1. GPS unavailable (null coords, no invented coords, skips Safe Haven lookup)
    resp_unavail = client.post(
        "/api/v1/sos/trigger",
        json={"location_source": "unavailable", "battery_level": 41},
        headers=stu_headers,
    )
    assert resp_unavail.status_code == 201
    unavail_data = resp_unavail.json()
    assert unavail_data["location_status"] == "unavailable"
    assert unavail_data["location_age_seconds"] is None
    assert unavail_data["nearest_haven"] is None
    assert len(geo_calls) == 0

    # 2. Client claims "live" with age=61s -> server classifies STALE (> 60s)
    resp_aged = client.post(
        "/api/v1/sos/trigger",
        json={
            "latitude": 10.0,
            "longitude": 10.0,
            "location_source": "live",
            "location_age_seconds": 61,
            "location_accuracy_m": 18.0,
        },
        headers=stu_headers,
    )
    assert resp_aged.status_code == 201
    aged_data = resp_aged.json()
    assert aged_data["location_status"] == "stale"
    assert aged_data["location_age_seconds"] == 61
    assert aged_data["nearest_haven"] is not None
    assert len(geo_calls) == 1

    # 3. Source is last_known (even with age=5s) -> server classifies STALE
    resp_last = client.post(
        "/api/v1/sos/trigger",
        json={
            "latitude": 10.0,
            "longitude": 10.0,
            "location_source": "last_known",
            "location_age_seconds": 5,
        },
        headers=stu_headers,
    )
    assert resp_last.status_code == 201
    assert resp_last.json()["location_status"] == "stale"
    assert resp_last.json()["location_age_seconds"] == 5

    # 4. Boundary live age=60s -> stays LIVE
    resp_live = client.post(
        "/api/v1/sos/trigger",
        json={
            "latitude": 10.0,
            "longitude": 10.0,
            "location_source": "live",
            "location_age_seconds": 60,
        },
        headers=stu_headers,
    )
    assert resp_live.status_code == 201
    assert resp_live.json()["location_status"] == "live"
    assert resp_live.json()["location_age_seconds"] == 60

    # Active incidents feed exposes nullable coords, location_status, and age cleanly
    feed = client.get("/api/v1/sos/active", headers=grd_headers).json()
    by_id = {item["incident_id"]: item for item in feed}

    unavail_inc = by_id[unavail_data["incident_id"]]
    assert unavail_inc["latitude"] is None
    assert unavail_inc["longitude"] is None
    assert unavail_inc["location_status"] == "unavailable"
    assert unavail_inc["nearest_haven"] is None

    aged_inc = by_id[aged_data["incident_id"]]
    assert aged_inc["location_status"] == "stale"
    assert aged_inc["location_age_seconds"] == 61
    assert aged_inc["location_accuracy_m"] == 18.0


def test_fcm_push_payload_labels_unavailable_and_stale_locations(monkeypatch):
    captured_messages = []
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "1")
    monkeypatch.setattr(fcm_service, "get_fcm_app", lambda: object())
    monkeypatch.setattr(
        fcm_service.messaging,
        "MulticastMessage",
        lambda **kwargs: SimpleNamespace(**kwargs),
    )

    def fake_send_each(msg, app=None):
        captured_messages.append(msg.data)
        return SimpleNamespace(success_count=1, failure_count=0, responses=[])

    monkeypatch.setattr(fcm_service.messaging, "send_each_for_multicast", fake_send_each)

    # 1. Unavailable location
    fcm_service.send_emergency_push(
        ["tok_guard_1"],
        {
            "incident_id": "INC_FCM_UNAVAIL",
            "user_id": "STU_LOC",
            "location_status": "unavailable",
            "latitude": None,
            "longitude": None,
            "visual_otp_code": "AMBER FALCON",
            "visual_otp_color": "#FFBF00",
            "nearest_haven": None,
        },
    )
    assert captured_messages[0]["location_status"] == "unavailable"
    assert captured_messages[0]["location_summary"] == "location unavailable"
    assert "location unavailable" in captured_messages[0]["nearest_haven_name"]
    assert "latitude" not in captured_messages[0]
    assert "longitude" not in captured_messages[0]

    # 2. Stale location (180s -> 3m old)
    fcm_service.send_emergency_push(
        ["tok_guard_1"],
        {
            "incident_id": "INC_FCM_STALE",
            "user_id": "STU_LOC",
            "location_status": "stale",
            "location_age_seconds": 180,
            "latitude": 10.0,
            "longitude": 10.0,
            "visual_otp_code": "BLUE EAGLE",
            "visual_otp_color": "#00A8FF",
            "nearest_haven": {"name": "Library Haven", "distance_m": 112.0},
        },
    )
    assert captured_messages[1]["location_status"] == "stale"
    assert captured_messages[1]["location_summary"] == "stale location (3m old)"
    assert "stale location (3m old)" in captured_messages[1]["nearest_haven_name"]


def test_console_renders_stale_amber_ring_and_unavailable_gps_safely():
    html = Path("web/console/index.html").read_text(encoding="utf-8")
    assert "resolveLocationStatus" in html
    assert "formatStalePillLabel" in html
    assert "GPS unavailable" in html
    assert "Stale GPS (" in html
    assert "color: '#f59e0b'" in html
    assert ".innerHTML" not in html


def test_migration_004_and_schema_support_nullable_coords_and_location_meta():
    mig = Path("backend/migrations/004_location_meta.sql").read_text(encoding="utf-8")
    assert "BEGIN;" in mig and "COMMIT;" in mig
    assert "DROP NOT NULL" in mig
    assert "ADD COLUMN IF NOT EXISTS location_status" in mig
    assert "ADD COLUMN IF NOT EXISTS location_source" in mig
    assert "ADD COLUMN IF NOT EXISTS location_age_seconds" in mig
    assert "ADD COLUMN IF NOT EXISTS location_accuracy_m" in mig
    assert "001_auth.sql" in mig and "003_campus.sql" in mig

    schema = Path("backend/schema.sql").read_text(encoding="utf-8")
    assert "location_status TEXT NOT NULL DEFAULT 'live'" in schema
    assert "latitude FLOAT8," in schema and "longitude FLOAT8," in schema
