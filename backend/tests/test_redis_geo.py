from backend.redis_geo import (
    SANCTUARIES_GEO_KEY,
    find_nearby_sanctuaries_redis,
    get_redis_client,
    seed_sanctuaries_redis,
)


class FakeRedisClient:
    def __init__(self):
        self.geoadd_calls = []
        self.geosearch_calls = []
        self.card_count = 6

    def zcard(self, key):
        return self.card_count

    def geoadd(self, key, values):
        self.geoadd_calls.append((key, values))
        return len(values) // 3

    def geosearch(self, name, **kwargs):
        self.geosearch_calls.append((name, kwargs))
        # Return mock Redis GEOSEARCH entry: [member, dist, (lon, lat)]
        return [["SANC_01", 116.4, (80.233500, 26.513200)]]


class FailingRedisClient:
    def zcard(self, key):
        raise ConnectionError("Simulated Upstash timeout")


def test_seed_sanctuaries_uses_lon_then_lat_order():
    fake = FakeRedisClient()
    sample = [
        {
            "id": "SANC_01",
            "name": "24/7 Library Desk",
            "latitude": 26.513200,
            "longitude": 80.233500,
            "is_active": True,
        }
    ]
    count = seed_sanctuaries_redis(sanctuaries=sample, client=fake)
    assert count == 1
    assert len(fake.geoadd_calls) == 1

    key, values = fake.geoadd_calls[0]
    assert key == SANCTUARIES_GEO_KEY
    # Longitude MUST be index 0, Latitude index 1, ID index 2
    assert values == [80.233500, 26.513200, "SANC_01"]


def test_find_nearby_sanctuaries_redis_parses_lon_lat():
    fake = FakeRedisClient()
    results = find_nearby_sanctuaries_redis(
        lat=26.512300,
        lon=80.232900,
        max_radius_m=500.0,
        min_radius_m=0.0,
        client=fake,
    )
    assert len(results) == 1
    assert results[0]["id"] == "SANC_01"
    assert results[0]["name"] == "24/7 Library Desk"
    assert results[0]["latitude"] == 26.513200
    assert results[0]["longitude"] == 80.233500
    assert results[0]["distance_m"] == 116.4


def test_find_nearby_sanctuaries_redis_falls_back_to_haversine():
    failing = FailingRedisClient()
    results = find_nearby_sanctuaries_redis(
        lat=26.512300,
        lon=80.232900,
        max_radius_m=500.0,
        min_radius_m=0.0,
        client=failing,
    )
    assert len(results) == 5
    assert results[0]["id"] == "SANC_01"


def test_non_redis_scheme_url_returns_none_safely(monkeypatch):
    monkeypatch.delenv("ASAP_USE_LOCAL_MOCK", raising=False)
    monkeypatch.setenv("UPSTASH_REDIS_URL", "https://example.upstash.io")
    assert get_redis_client() is None


def test_masked_password_url_returns_none_safely(monkeypatch):
    monkeypatch.delenv("ASAP_USE_LOCAL_MOCK", raising=False)
    monkeypatch.setenv("UPSTASH_REDIS_URL", "rediss://default:********@working-fawn.upstash.io:6379")
    assert get_redis_client() is None
