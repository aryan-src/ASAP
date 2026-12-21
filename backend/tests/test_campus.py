import hashlib
import io
import json
import logging
from pathlib import Path
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from backend import auth, db, fcm_service, redis_geo
from backend.main import app
from backend.scripts import seed_campus, seed_users


@pytest.fixture(autouse=True)
def clean_campus_state(monkeypatch):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "1")
    monkeypatch.delenv("ASAP_MOCK_SEED_USERS", raising=False)
    db.clear_local_mock_stores()
    auth.login_rate_limiter.reset()
    auth.pin_rate_limiter.reset()
    yield
    db.clear_local_mock_stores()
    auth.login_rate_limiter.reset()
    auth.pin_rate_limiter.reset()


client = TestClient(app)


def _seed_two_campuses():
    db.upsert_campus(
        {
            "id": "campus_a",
            "name": "Alpha Test Campus",
            "center_lat": 11.0,
            "center_lon": 21.0,
            "radius_m": 500.0,
            "min_radius_m": 0.0,
            "is_active": True,
        }
    )
    db.sync_campus_sanctuaries(
        "campus_a",
        [
            {
                "id": "CAMP_A_SANC_1",
                "name": "Alpha Library Haven",
                "type": "study_hub",
                "latitude": 11.001,
                "longitude": 21.001,
                "contact_phone": "+000000000101",
                "is_active": True,
            },
            {
                "id": "CAMP_A_SANC_INACTIVE",
                "name": "Closed Booth",
                "type": "security_post",
                "latitude": 11.0001,
                "longitude": 21.0001,
                "contact_phone": "+000000000102",
                "is_active": False,
            },
        ],
    )

    db.upsert_campus(
        {
            "id": "campus_b",
            "name": "Beta Test Campus",
            "center_lat": 12.0,
            "center_lon": 22.0,
            "radius_m": 800.0,
            "min_radius_m": 0.0,
            "is_active": True,
        }
    )
    db.sync_campus_sanctuaries(
        "campus_b",
        [
            {
                "id": "CAMP_B_SANC_1",
                "name": "Beta Gate Haven",
                "type": "security_post",
                "latitude": 12.001,
                "longitude": 22.001,
                "contact_phone": "+000000000201",
                "is_active": True,
            }
        ],
    )

    db.upsert_user(
        campus_reg_id="STU_CA",
        full_name="Student Campus A",
        role="student",
        campus_id="campus_a",
        password_hash=auth.hash_secret("pass-stu-ca"),
        real_pin_hash=auth.hash_secret("1111"),
        duress_pin_hash=auth.hash_secret("9991"),
    )
    db.upsert_user(
        campus_reg_id="STU_CB",
        full_name="Student Campus B",
        role="student",
        campus_id="campus_b",
        password_hash=auth.hash_secret("pass-stu-cb"),
        real_pin_hash=auth.hash_secret("2222"),
        duress_pin_hash=auth.hash_secret("9992"),
    )
    db.upsert_user(
        campus_reg_id="GRD_CA",
        full_name="Guard Campus A",
        role="guard",
        campus_id="campus_a",
        password_hash=auth.hash_secret("pass-grd-ca"),
    )
    db.upsert_user(
        campus_reg_id="GRD_CB",
        full_name="Guard Campus B",
        role="guard",
        campus_id="campus_b",
        password_hash=auth.hash_secret("pass-grd-cb"),
    )
    db.upsert_user(
        campus_reg_id="ADM_CROSS",
        full_name="Cross Campus Admin",
        role="admin",
        campus_id=None,
        password_hash=auth.hash_secret("pass-adm-cross"),
    )


def _auth_headers(user_id: str, password: str) -> dict[str, str]:
    resp = client.post(
        "/api/v1/auth/login",
        json={"user_id": user_id, "password": password},
    )
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


def test_campus_config_endpoint_per_role_and_scoping():
    _seed_two_campuses()
    stu_a = _auth_headers("STU_CA", "pass-stu-ca")
    grd_a = _auth_headers("GRD_CA", "pass-grd-ca")
    grd_b = _auth_headers("GRD_CB", "pass-grd-cb")
    adm = _auth_headers("ADM_CROSS", "pass-adm-cross")

    # Unauthenticated -> 401
    assert client.get("/api/v1/campus/config").status_code == 401

    # Student A & Guard A get Campus A config + only active Campus A havens
    for hdr in (stu_a, grd_a):
        resp = client.get("/api/v1/campus/config", headers=hdr)
        assert resp.status_code == 200
        body = resp.json()
        assert body["campus_id"] == "campus_a"
        assert body["name"] == "Alpha Test Campus"
        assert body["center_lat"] == 11.0
        assert body["center_lon"] == 21.0
        assert body["radius_m"] == 500.0
        assert body["min_radius_m"] == 0.0
        assert [s["id"] for s in body["sanctuaries"]] == ["CAMP_A_SANC_1"]

    # Student A / Guard A cannot request another campus via query param
    assert client.get("/api/v1/campus/config?campus_id=campus_b", headers=stu_a).status_code == 403
    assert client.get("/api/v1/campus/config?campus_id=campus_b", headers=grd_a).status_code == 403

    # Guard B gets Campus B
    resp_b = client.get("/api/v1/campus/config", headers=grd_b)
    assert resp_b.status_code == 200
    assert resp_b.json()["campus_id"] == "campus_b"
    assert resp_b.json()["radius_m"] == 800.0

    # Cross-campus Admin defaults to first active campus (campus_a) or can pick ?campus_id=campus_b
    adm_default = client.get("/api/v1/campus/config", headers=adm)
    assert adm_default.status_code == 200
    assert adm_default.json()["campus_id"] == "campus_a"

    adm_b = client.get("/api/v1/campus/config?campus_id=campus_b", headers=adm)
    assert adm_b.status_code == 200
    assert adm_b.json()["campus_id"] == "campus_b"


def test_incident_feed_audio_sanctuaries_and_fcm_isolated_by_campus(monkeypatch):
    _seed_two_campuses()
    dispatched = []
    monkeypatch.setattr(
        fcm_service,
        "send_emergency_push",
        lambda tokens, incident_data: dispatched.append((list(tokens), incident_data["incident_id"])) or len(tokens),
    )

    stu_a = _auth_headers("STU_CA", "pass-stu-ca")
    stu_b = _auth_headers("STU_CB", "pass-stu-cb")
    grd_a = _auth_headers("GRD_CA", "pass-grd-ca")
    grd_b = _auth_headers("GRD_CB", "pass-grd-cb")
    adm = _auth_headers("ADM_CROSS", "pass-adm-cross")

    # Register FCM tokens for both guards
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": "fcm-guard-campus-a"},
            headers=grd_a,
        ).status_code
        == 200
    )
    assert (
        client.post(
            "/api/v1/users/fcm-token",
            json={"fcm_token": "fcm-guard-campus-b"},
            headers=grd_b,
        ).status_code
        == 200
    )

    # Campus A student triggers SOS -> only Campus A guard receives push
    trig_a = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 11.0, "longitude": 21.0},
        headers=stu_a,
    )
    assert trig_a.status_code == 201
    inc_a = trig_a.json()["incident_id"]
    assert trig_a.json()["nearest_haven"]["id"] == "CAMP_A_SANC_1"
    assert dispatched == [(["fcm-guard-campus-a"], inc_a)]

    # Upload audio clip to Campus A incident
    audio_bytes = b"CAMPUS_A_AUDIO"
    sha = hashlib.sha256(audio_bytes).hexdigest()
    assert (
        client.post(
            f"/api/v1/sos/{inc_a}/audio",
            files={"file": ("clip.m4a", io.BytesIO(audio_bytes), "audio/mp4")},
            data={"chunk_index": 1, "sha256_hash": sha, "recorded_at": "2026-12-19T12:00:00Z"},
            headers=stu_a,
        ).status_code
        == 200
    )

    # Campus B student triggers SOS -> only Campus B guard receives push
    trig_b = client.post(
        "/api/v1/sos/trigger",
        json={"latitude": 12.0, "longitude": 22.0},
        headers=stu_b,
    )
    assert trig_b.status_code == 201
    inc_b = trig_b.json()["incident_id"]
    assert trig_b.json()["nearest_haven"]["id"] == "CAMP_B_SANC_1"
    assert dispatched[1] == (["fcm-guard-campus-b"], inc_b)

    # Guard A sees ONLY Campus A incident; Guard B sees ONLY Campus B incident; Admin sees BOTH
    list_a = client.get("/api/v1/sos/active", headers=grd_a).json()
    list_b = client.get("/api/v1/sos/active", headers=grd_b).json()
    list_adm = client.get("/api/v1/sos/active", headers=adm).json()
    list_adm_b = client.get("/api/v1/sos/active?campus_id=campus_b", headers=adm).json()

    assert [i["incident_id"] for i in list_a] == [inc_a]
    assert list_a[0]["campus_id"] == "campus_a"
    assert [i["incident_id"] for i in list_b] == [inc_b]
    assert {i["incident_id"] for i in list_adm} == {inc_a, inc_b}
    assert [i["incident_id"] for i in list_adm_b] == [inc_b]

    # Guard cannot query another campus or read another campus incident's audio
    assert client.get("/api/v1/sos/active?campus_id=campus_b", headers=grd_a).status_code == 403
    assert client.get(f"/api/v1/sos/{inc_a}/audio", headers=grd_a).status_code == 200
    assert client.get(f"/api/v1/sos/{inc_a}/audio", headers=grd_b).status_code == 403
    assert client.get(f"/api/v1/sos/{inc_a}/audio", headers=adm).status_code == 200

    # Sanctuaries scoped per campus for student/guard, cross-campus for admin
    assert [s["id"] for s in client.get("/api/v1/sanctuaries", headers=stu_a).json()] == ["CAMP_A_SANC_1"]
    assert [s["id"] for s in client.get("/api/v1/sanctuaries", headers=grd_b).json()] == ["CAMP_B_SANC_1"]
    assert {s["id"] for s in client.get("/api/v1/sanctuaries", headers=adm).json()} == {
        "CAMP_A_SANC_1",
        "CAMP_B_SANC_1",
    }


def test_legacy_unassigned_user_gets_clear_403_until_campus_assigned():
    _seed_two_campuses()
    db.upsert_user(
        campus_reg_id="LEGACY_GRD",
        full_name="Legacy Guard",
        role="guard",
        campus_id=None,
        password_hash=auth.hash_secret("pass-legacy-grd"),
    )
    legacy_hdr = _auth_headers("LEGACY_GRD", "pass-legacy-grd")

    cfg_resp = client.get("/api/v1/campus/config", headers=legacy_hdr)
    assert cfg_resp.status_code == 403
    assert "not assigned to a campus" in cfg_resp.json()["detail"]
    assert client.get("/api/v1/sos/active", headers=legacy_hdr).status_code == 403
    assert client.get("/api/v1/sanctuaries", headers=legacy_hdr).status_code == 403


def test_real_mode_never_falls_back_to_mock_or_hardcoded_coords(monkeypatch, caplog):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "0")
    monkeypatch.setenv("JWT_SECRET", "real-mode-test-secret-32-chars-minimum")
    monkeypatch.setattr(db, "get_supabase_client", lambda: None)

    assert db.list_campuses() == []
    assert db.get_campus(db.MOCK_CAMPUS_ID) is None
    assert db.get_sanctuaries_map() == {}

    # Clear error on /api/v1/campus/config when no campus is seeded in real mode
    adm_tok = auth.create_access_token("ADM_01", "admin", campus_id=None)
    with caplog.at_level(logging.WARNING):
        with TestClient(app) as real_client:
            resp = real_client.get(
                "/api/v1/campus/config",
                headers={"Authorization": f"Bearer {adm_tok}"},
            )
            assert resp.status_code == 404
            assert "seed_campus" in resp.json()["detail"]

    assert any("No active campuses found" in rec.message for rec in caplog.records)


def test_mock_mode_startup_loads_synthetic_test_campus(monkeypatch):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "1")
    db.clear_local_mock_stores()

    with TestClient(app) as mock_client:
        adm_tok = auth.create_access_token("ADM_01", "admin", campus_id=None)
        resp = mock_client.get(
            "/api/v1/campus/config",
            headers={"Authorization": f"Bearer {adm_tok}"},
        )
        assert resp.status_code == 200
        body = resp.json()
        assert body["campus_id"] == db.MOCK_CAMPUS_ID
        assert body["name"] == "Test Campus (mock)"
        assert body["center_lat"] == 10.0
        assert body["center_lon"] == 10.0


def test_checked_in_campus_templates_require_allow_placeholders_flag(monkeypatch):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "0")
    monkeypatch.setattr(seed_campus, "load_backend_env", lambda: None)
    monkeypatch.setattr(db, "get_supabase_client", lambda: object())
    monkeypatch.setattr(redis_geo, "get_redis_client", lambda: None)

    for template_name in ("demo.json", "lpu.json", "pw_lko_demo.example.json"):
        path = seed_campus.DEFAULT_CAMPUS_DATA_DIR / template_name
        assert path.exists()
        with pytest.raises(seed_campus.PlaceholderDataError) as exc_info:
            seed_campus.seed_campuses(files=[path], allow_placeholders=False)
        msg = str(exc_info.value)
        assert "0.0" in msg or "TODO" in msg


def test_seed_campus_without_file_skips_examples_and_placeholders_cleanly(
    tmp_path: Path, monkeypatch, capsys
):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "0")
    monkeypatch.setattr(seed_campus, "load_backend_env", lambda: None)
    monkeypatch.setattr(db, "get_supabase_client", lambda: object())
    monkeypatch.setattr(redis_geo, "get_redis_client", lambda: None)
    monkeypatch.setattr(db, "upsert_campus", lambda c: c)
    monkeypatch.setattr(db, "sync_campus_sanctuaries", lambda _cid, s: {"upserted": len(s), "deactivated": 0})

    # Write an example file, a placeholder file, and a filled campus file
    (tmp_path / "alpha.example.json").write_text(
        json.dumps(
            {
                "campus_id": "alpha_ex",
                "name": "Example Campus",
                "center_lat": 14.5,
                "center_lon": 24.5,
                "radius_m": 500.0,
                "min_radius_m": 0.0,
                "sanctuaries": [
                    {
                        "id": "EX_01",
                        "name": "Gate",
                        "type": "security_post",
                        "latitude": 14.501,
                        "longitude": 24.501,
                        "contact_phone": "+000000000401",
                    }
                ],
            }
        ),
        encoding="utf-8",
    )
    (tmp_path / "unfilled.json").write_text(
        json.dumps(
            {
                "campus_id": "unfilled",
                "name": "TODO: Fill Name",
                "center_lat": 0.0,
                "center_lon": 0.0,
                "radius_m": 500.0,
                "min_radius_m": 0.0,
                "sanctuaries": [],
            }
        ),
        encoding="utf-8",
    )
    (tmp_path / "ready.json").write_text(
        json.dumps(
            {
                "campus_id": "ready_u",
                "name": "Ready Campus",
                "center_lat": 15.5,
                "center_lon": 25.5,
                "radius_m": 500.0,
                "min_radius_m": 0.0,
                "sanctuaries": [
                    {
                        "id": "RDY_01",
                        "name": "Ready Haven",
                        "type": "study_hub",
                        "latitude": 15.501,
                        "longitude": 25.501,
                        "contact_phone": "+000000000402",
                    }
                ],
            }
        ),
        encoding="utf-8",
    )

    outcomes = seed_campus.seed_campuses(files=None, data_dir=tmp_path)
    out = capsys.readouterr().out
    assert [entry["campus_id"] for entry in outcomes] == ["ready_u"]
    assert "Skipping example template: alpha.example.json" in out
    assert "Skipping unfilled.json: contains 0.0/TODO placeholders" in out

    # If NO ready files exist, running without --file returns [] cleanly instead of raising
    (tmp_path / "ready.json").unlink()
    empty_outcomes = seed_campus.seed_campuses(files=None, data_dir=tmp_path)
    out_empty = capsys.readouterr().out
    assert empty_outcomes == []
    assert "No ready campus files to seed" in out_empty


def test_seed_campus_seeds_idempotently_clears_redis_and_deactivates_stale(
    tmp_path: Path, monkeypatch
):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "0")
    monkeypatch.setattr(seed_campus, "load_backend_env", lambda: None)
    monkeypatch.setattr(db, "get_supabase_client", lambda: object())

    campus_file = tmp_path / "fixture.json"
    campus_file.write_text(
        json.dumps(
            {
                "campus_id": "fixture_u",
                "name": "Fixture University",
                "center_lat": 14.5,
                "center_lon": 24.5,
                "radius_m": 600.0,
                "min_radius_m": 0.0,
                "sanctuaries": [
                    {
                        "id": "FIX_U_01",
                        "name": "North Gate",
                        "type": "security_post",
                        "latitude": 14.501,
                        "longitude": 24.501,
                        "contact_phone": "+000000000301",
                    },
                    {
                        "id": "FIX_U_02",
                        "name": "Library Desk",
                        "type": "study_hub",
                        "latitude": 14.499,
                        "longitude": 24.499,
                        "contact_phone": "+000000000302",
                    },
                ],
            }
        ),
        encoding="utf-8",
    )

    stored_campuses = {}
    stored_sanctuaries = {}

    class FakeRedis:
        def __init__(self):
            self.deleted = []
            self.geoadded = []

        def delete(self, *keys):
            self.deleted.append(list(keys))
            return len(keys)

        def geoadd(self, key, values):
            self.geoadded.append((key, list(values)))
            return len(values) // 3

    fake_redis = FakeRedis()
    monkeypatch.setattr(redis_geo, "get_redis_client", lambda: fake_redis)
    monkeypatch.setattr(
        db,
        "upsert_campus",
        lambda c: stored_campuses.__setitem__(c["id"], dict(c)) or c,
    )

    def fake_sync(campus_id, sanctuaries):
        incoming = {s["id"] for s in sanctuaries}
        deactivated = 0
        for row in stored_sanctuaries.values():
            if row["campus_id"] == campus_id and row["id"] not in incoming and row["is_active"]:
                row["is_active"] = False
                deactivated += 1
        for s in sanctuaries:
            stored_sanctuaries[s["id"]] = dict(s, campus_id=campus_id, is_active=True)
        return {"upserted": len(sanctuaries), "deactivated": deactivated}

    monkeypatch.setattr(db, "sync_campus_sanctuaries", fake_sync)

    res1 = seed_campus.seed_campuses(files=[campus_file])
    assert len(res1) == 1
    assert res1[0]["campus_id"] == "fixture_u"
    assert res1[0]["sanctuaries_upserted"] == 2
    assert res1[0]["redis_seeded"] == 2
    assert ["sanctuaries:fixture_u", "sanctuaries"] in fake_redis.deleted
    assert fake_redis.geoadded[-1][0] == "sanctuaries:fixture_u"

    # Second run removes FIX_U_02 -> deactivated count becomes 1 and Redis replaced
    campus_file.write_text(
        json.dumps(
            {
                "campus_id": "fixture_u",
                "name": "Fixture University",
                "center_lat": 14.5,
                "center_lon": 24.5,
                "radius_m": 600.0,
                "min_radius_m": 0.0,
                "sanctuaries": [
                    {
                        "id": "FIX_U_01",
                        "name": "North Gate",
                        "type": "security_post",
                        "latitude": 14.501,
                        "longitude": 24.501,
                        "contact_phone": "+000000000301",
                    }
                ],
            }
        ),
        encoding="utf-8",
    )
    res2 = seed_campus.seed_campuses(files=[campus_file])
    assert res2[0]["sanctuaries_deactivated"] == 1
    assert res2[0]["redis_seeded"] == 1
    assert stored_sanctuaries["FIX_U_02"]["is_active"] is False


def test_seed_users_requires_campus_and_rejects_placeholders(monkeypatch):
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "0")
    monkeypatch.setattr(seed_users, "load_backend_env", lambda: None)
    monkeypatch.setattr(db, "get_supabase_client", lambda: object())
    monkeypatch.delenv("SEED_CAMPUS_ID", raising=False)

    with pytest.raises(RuntimeError, match="SEED_CAMPUS_ID"):
        seed_users.seed_users()

    monkeypatch.setenv("SEED_CAMPUS_ID", "missing_campus")
    monkeypatch.setattr(db, "get_campus", lambda cid: None)
    with pytest.raises(RuntimeError, match="does not exist"):
        seed_users.seed_users()

    # Placeholder campus in DB must be rejected unless --allow-placeholders is passed
    monkeypatch.setenv("SEED_CAMPUS_ID", "demo")
    monkeypatch.setattr(
        db,
        "get_campus",
        lambda cid: {
            "id": "demo",
            "name": "TODO: Demo Campus Name",
            "center_lat": 0.0,
            "center_lon": 0.0,
            "radius_m": 500.0,
            "min_radius_m": 0.0,
            "is_active": True,
        },
    )
    monkeypatch.setattr(db, "get_sanctuaries_map", lambda **_kwargs: {})
    with pytest.raises(seed_campus.PlaceholderDataError):
        seed_users.seed_users(allow_placeholders=False)


def test_web_console_uses_dynamic_campus_config_with_no_hardcoded_coords():
    html = client.get("/dashboard").text
    assert "/api/v1/campus/config" in html
    assert "26.5123" not in html
    assert "80.2329" not in html
    assert "CAMPUS_CENTER" not in html
    assert "tile.openstreetmap.org" not in html
    assert "Map tiles not configured" in html
    assert "L.circle(" not in html


def test_campus_config_map_tile_resolution_and_key_scrubbing(monkeypatch, caplog, capsys):
    _seed_two_campuses()
    grd_a = _auth_headers("GRD_CA", "pass-grd-ca")

    # 1. Unauthenticated caller cannot inspect map config or tile key
    assert client.get("/api/v1/campus/config").status_code == 401

    # 2. Unset MAP_TILE_URL returns tile_url=None (never falls back to tile.openstreetmap.org)
    monkeypatch.delenv("MAP_TILE_URL", raising=False)
    monkeypatch.delenv("MAP_TILE_KEY", raising=False)
    monkeypatch.delenv("MAP_TILE_ATTRIBUTION", raising=False)
    monkeypatch.delenv("MAP_TILE_MAX_ZOOM", raising=False)

    empty_resp = client.get("/api/v1/campus/config", headers=grd_a)
    assert empty_resp.status_code == 200
    empty_map = empty_resp.json()["map"]
    assert empty_map == {"tile_url": None, "attribution": "", "maxZoom": 19}

    # 3. {key} placeholder without MAP_TILE_KEY returns tile_url=None rather than broken literal {key}
    monkeypatch.setenv("MAP_TILE_URL", "https://tiles.example.com/v1/{z}/{x}/{y}.png?key={key}")
    monkeypatch.delenv("MAP_TILE_KEY", raising=False)
    missing_key_resp = client.get("/api/v1/campus/config", headers=grd_a)
    assert missing_key_resp.status_code == 200
    assert missing_key_resp.json()["map"]["tile_url"] is None

    # 4. Configured MAP_TILE_URL + MAP_TILE_KEY + MAP_TILE_ATTRIBUTION resolves cleanly and never logs key
    caplog.set_level(logging.DEBUG)
    tile_secret = "super-secret-tile-provider-key-987"
    monkeypatch.setenv("MAP_TILE_URL", "https://tiles.example.com/v1/{z}/{x}/{y}.png?key={key}")
    monkeypatch.setenv("MAP_TILE_KEY", tile_secret)
    monkeypatch.setenv("MAP_TILE_ATTRIBUTION", "© Example Map Tiles")
    monkeypatch.setenv("MAP_TILE_MAX_ZOOM", "20")

    ok_resp = client.get("/api/v1/campus/config", headers=grd_a)
    assert ok_resp.status_code == 200
    assert ok_resp.json()["map"] == {
        "tile_url": f"https://tiles.example.com/v1/{{z}}/{{x}}/{{y}}.png?key={tile_secret}",
        "attribution": "© Example Map Tiles",
        "maxZoom": 20,
    }

    combined_logs = caplog.text + "\n" + capsys.readouterr().out
    assert tile_secret not in combined_logs

    # 5. Template without {key} resolves even when MAP_TILE_KEY is empty
    monkeypatch.setenv("MAP_TILE_URL", "https://selfhosted.campus.edu/tiles/{z}/{x}/{y}.png")
    monkeypatch.delenv("MAP_TILE_KEY", raising=False)
    monkeypatch.delenv("MAP_TILE_MAX_ZOOM", raising=False)
    no_placeholder_resp = client.get("/api/v1/campus/config", headers=grd_a)
    assert no_placeholder_resp.status_code == 200
    assert no_placeholder_resp.json()["map"]["tile_url"] == "https://selfhosted.campus.edu/tiles/{z}/{x}/{y}.png"
    assert no_placeholder_resp.json()["map"]["maxZoom"] == 19


def test_dev_mock_user_seeding_startup_and_real_mode_refusal(monkeypatch, capsys):
    # Real mode MUST refuse ASAP_MOCK_SEED_USERS=1
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "0")
    monkeypatch.setenv("ASAP_MOCK_SEED_USERS", "1")
    monkeypatch.setenv("JWT_SECRET", "real-mode-test-secret-32-chars-minimum")
    with pytest.raises(RuntimeError, match="ASAP_USE_LOCAL_MOCK=1"):
        db.seed_mock_users(auth.hash_secret)
    with pytest.raises(RuntimeError, match="ASAP_USE_LOCAL_MOCK=1"):
        with TestClient(app):
            pass
    assert db.local_users_db == {}

    # Mock mode with BOTH flags seeds ADM_01, GRD_01, STU_101 with random creds printed once
    monkeypatch.setenv("ASAP_USE_LOCAL_MOCK", "1")
    monkeypatch.setenv("ASAP_MOCK_SEED_USERS", "1")
    db.clear_local_mock_stores()

    with TestClient(app) as mock_client:
        captured_first = capsys.readouterr().out
        assert "user_id=ADM_01" in captured_first
        assert "user_id=GRD_01" in captured_first
        assert "user_id=STU_101" in captured_first
        assert "real_pin=" in captured_first
        assert "duress_pin=" in captured_first

        assert set(db.local_users_db.keys()) == {"ADM_01", "GRD_01", "STU_101"}
        assert db.local_users_db["ADM_01"]["campus_id"] is None
        assert db.local_users_db["GRD_01"]["campus_id"] == db.MOCK_CAMPUS_ID
        assert db.local_users_db["STU_101"]["campus_id"] == db.MOCK_CAMPUS_ID

        # Extract printed GRD_01 password and verify live login + campus config works
        grd_line = next(
            line for line in captured_first.splitlines() if "user_id=GRD_01" in line
        )
        grd_password = grd_line.split("password=")[1].strip()
        login_resp = mock_client.post(
            "/api/v1/auth/login",
            json={"user_id": "GRD_01", "password": grd_password},
        )
        assert login_resp.status_code == 200
        tok = login_resp.json()["access_token"]

        cfg_resp = mock_client.get(
            "/api/v1/campus/config",
            headers={"Authorization": f"Bearer {tok}"},
        )
        assert cfg_resp.status_code == 200
        assert cfg_resp.json()["name"] == "Test Campus (mock)"

        # Calling seed_mock_users again does not overwrite existing users or re-generate
        assert db.seed_mock_users(auth.hash_secret) == []
