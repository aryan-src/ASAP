from backend.redis_geo import (
    LEGACY_SANCTUARIES_GEO_KEY,
    clear_campus_redis_keys,
    find_nearby_sanctuaries_redis,
    get_redis_client,
    sanctuaries_geo_key,
    seed_sanctuaries_redis,
)

FIXTURE_SANCTUARIES = {
    "FIX_SANC_01": {
        "id": "FIX_SANC_01",
        "campus_id": "campus_a",
        "name": "Fixture Library Haven",
        "type": "study_hub",
        "latitude": 10.0009,
        "longitude": 10.0006,
        "is_active": True,
    },
    "FIX_SANC_02": {
        "id": "FIX_SANC_02",
        "campus_id": "campus_a",
        "name": "Fixture Medical Center",
        "type": "medical",
        "latitude": 9.9987,
        "longitude": 9.9986,
        "is_active": True,
    },
}


class FakeRedisClient:
    def __init__(self):
        self.geoadd_calls = []
        self.geosearch_calls = []
        self.delete_calls = []
        self.card_count = 2

    def zcard(self, key):
        return self.card_count

    def delete(self, *keys):
        self.delete_calls.append(list(keys))
        return len(keys)

    def geoadd(self, key, values):
        self.geoadd_calls.append((key, values))
        return len(values) // 3

    def geosearch(self, name, **kwargs):
        self.geosearch_calls.append((name, kwargs))
        # Return mock Redis GEOSEARCH entry: [member, dist, (lon, lat)]
        return [
            ["FIX_SANC_01", 119.7, (10.0006, 10.0009)],
            ["STALE_OR_OTHER_CAMPUS", 50.0, (10.0001, 10.0001)],
        ]


class FailingRedisClient:
    def zcard(self, key):
        raise ConnectionError("Simulated Upstash timeout")


def test_seed_sanctuaries_uses_per_campus_key_and_lon_lat_order():
    fake = FakeRedisClient()
    sample = [
        FIXTURE_SANCTUARIES["FIX_SANC_01"],
        {
            "id": "OTHER_SANC",
            "campus_id": "campus_b",
            "name": "Other Campus Haven",
            "latitude": 20.0,
            "longitude": 20.0,
            "is_active": True,
        },
    ]
    count = seed_sanctuaries_redis(campus_id="campus_a", sanctuaries=sample, client=fake, replace=True)
    assert count == 1
    assert fake.delete_calls == [["sanctuaries:campus_a"]]
    assert len(fake.geoadd_calls) == 1

    key, values = fake.geoadd_calls[0]
    assert key == sanctuaries_geo_key("campus_a") == "sanctuaries:campus_a"
    # Longitude MUST be index 0, Latitude index 1, ID index 2
    assert values == [10.0006, 10.0009, "FIX_SANC_01"]


def test_clear_campus_redis_keys_evicts_campus_and_legacy_key():
    fake = FakeRedisClient()
    deleted = clear_campus_redis_keys("campus_a", client=fake)
    assert deleted == 2
    assert fake.delete_calls == [["sanctuaries:campus_a", LEGACY_SANCTUARIES_GEO_KEY]]


def test_find_nearby_sanctuaries_redis_parses_lon_lat_and_drops_stale():
    fake = FakeRedisClient()
    results = find_nearby_sanctuaries_redis(
        lat=10.0,
        lon=10.0,
        campus_id="campus_a",
        max_radius_m=500.0,
        min_radius_m=0.0,
        sanctuary_lookup=FIXTURE_SANCTUARIES,
        client=fake,
    )
    assert fake.geosearch_calls[0][0] == "sanctuaries:campus_a"
    assert len(results) == 1
    assert results[0]["id"] == "FIX_SANC_01"
    assert results[0]["name"] == "Fixture Library Haven"
    assert results[0]["latitude"] == 10.0009
    assert results[0]["longitude"] == 10.0006
    assert results[0]["distance_m"] == 119.7


def test_find_nearby_sanctuaries_redis_falls_back_to_haversine_without_hardcoded_coords():
    failing = FailingRedisClient()
    results = find_nearby_sanctuaries_redis(
        lat=10.0,
        lon=10.0,
        campus_id="campus_a",
        max_radius_m=500.0,
        min_radius_m=0.0,
        sanctuary_lookup=FIXTURE_SANCTUARIES,
        client=failing,
    )
    assert len(results) == 2
    assert results[0]["id"] == "FIX_SANC_01"

    assert (
        find_nearby_sanctuaries_redis(
            lat=10.0,
            lon=10.0,
            campus_id="campus_a",
            sanctuary_lookup={},
            client=failing,
        )
        == []
    )


def test_non_redis_scheme_url_returns_none_safely(monkeypatch):
    monkeypatch.delenv("ASAP_USE_LOCAL_MOCK", raising=False)
    monkeypatch.setenv("UPSTASH_REDIS_URL", "https://example.upstash.io")
    assert get_redis_client() is None


def test_masked_password_url_returns_none_safely(monkeypatch):
    monkeypatch.delenv("ASAP_USE_LOCAL_MOCK", raising=False)
    monkeypatch.setenv("UPSTASH_REDIS_URL", "rediss://default:********@working-fawn.upstash.io:6379")
    assert get_redis_client() is None
