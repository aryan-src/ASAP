import pytest
from backend.geo_math import (
    haversine_meters,
    find_nearby_sanctuaries,
)

# Synthetic test fixtures centered near (10.0, 10.0)
TEST_CENTER_LAT = 10.0
TEST_CENTER_LON = 10.0

TEST_SANCTUARIES = [
    {
        "id": "FIX_SANC_01",
        "campus_id": "fixture_campus",
        "name": "Fixture Library Haven",
        "type": "study_hub",
        "latitude": 10.0009,
        "longitude": 10.0006,
        "is_active": True,
    },
    {
        "id": "FIX_SANC_02",
        "campus_id": "fixture_campus",
        "name": "Fixture Health Center",
        "type": "medical",
        "latitude": 9.9987,
        "longitude": 9.9986,
        "is_active": True,
    },
    {
        "id": "FIX_SANC_03",
        "campus_id": "fixture_campus",
        "name": "Fixture Night Canteen",
        "type": "commercial",
        "latitude": 10.0022,
        "longitude": 10.0019,
        "is_active": True,
    },
    {
        "id": "FIX_SANC_04",
        "campus_id": "fixture_campus",
        "name": "Fixture North Booth",
        "type": "security_post",
        "latitude": 10.0032,
        "longitude": 9.9981,
        "is_active": True,
    },
    {
        "id": "FIX_SANC_05",
        "campus_id": "fixture_campus",
        "name": "Fixture South Gate",
        "type": "security_post",
        "latitude": 9.9969,
        "longitude": 10.0029,
        "is_active": True,
    },
    {
        "id": "FIX_SANC_06",
        "campus_id": "fixture_campus",
        "name": "Fixture Far Gate",
        "type": "security_post",
        "latitude": 10.0062,
        "longitude": 10.0051,
        "is_active": True,
    },
    {
        "id": "OTHER_CAMPUS_SANC",
        "campus_id": "other_campus",
        "name": "Other Campus Gate",
        "type": "security_post",
        "latitude": 10.0001,
        "longitude": 10.0001,
        "is_active": True,
    },
]


def test_same_point_returns_zero():
    """Two identical coordinates must yield 0 meters distance."""
    distance = haversine_meters(
        TEST_CENTER_LAT, TEST_CENTER_LON,
        TEST_CENTER_LAT, TEST_CENTER_LON,
    )
    assert distance == pytest.approx(0.0, abs=0.01)


def test_known_distance_accuracy():
    """
    1 degree of latitude is roughly 111,139 meters.
    A shift of 0.001 degrees latitude (~111.1m) should be accurate within +/-5m.
    """
    shifted_lat = TEST_CENTER_LAT + 0.001000
    distance = haversine_meters(
        TEST_CENTER_LAT, TEST_CENTER_LON,
        shifted_lat, TEST_CENTER_LON,
    )
    expected_approx = 111.19
    assert abs(distance - expected_approx) < 5.0


def test_no_built_in_fallback_when_sanctuaries_omitted():
    assert find_nearby_sanctuaries(TEST_CENTER_LAT, TEST_CENTER_LON) == []


def test_radius_500m_matching_exclusion_and_campus_filter():
    """
    From synthetic center (10.0, 10.0) for campus 'fixture_campus':
    - FIX_SANC_01 through FIX_SANC_05 within 500m must be included.
    - FIX_SANC_06 (~887m) and OTHER_CAMPUS_SANC must be excluded.
    """
    matches = find_nearby_sanctuaries(
        TEST_CENTER_LAT,
        TEST_CENTER_LON,
        max_radius_m=500.0,
        min_radius_m=0.0,
        sanctuaries=TEST_SANCTUARIES,
        campus_id="fixture_campus",
    )

    matched_ids = [m["id"] for m in matches]
    assert matches[0]["id"] == "FIX_SANC_01"
    assert 110.0 <= matches[0]["distance_m"] <= 130.0
    assert "FIX_SANC_06" not in matched_ids
    assert "OTHER_CAMPUS_SANC" not in matched_ids
    assert len(matches) == 5

    distances = [m["distance_m"] for m in matches]
    assert all(d <= 500.0 for d in distances)
    assert distances == sorted(distances)


def test_donut_geofencing_15m_exclusion():
    """
    If a user is standing inside FIX_SANC_01 (0m away), a 15m donut filter
    must exclude it and route to the next haven.
    """
    haven_lat = 10.0009
    haven_lon = 10.0006

    all_matches = find_nearby_sanctuaries(
        haven_lat,
        haven_lon,
        max_radius_m=500.0,
        min_radius_m=0.0,
        sanctuaries=TEST_SANCTUARIES,
        campus_id="fixture_campus",
    )
    assert all_matches[0]["id"] == "FIX_SANC_01"
    assert all_matches[0]["distance_m"] < 1.0

    donut_matches = find_nearby_sanctuaries(
        haven_lat,
        haven_lon,
        max_radius_m=500.0,
        min_radius_m=15.0,
        sanctuaries=TEST_SANCTUARIES,
        campus_id="fixture_campus",
    )
    donut_ids = [m["id"] for m in donut_matches]
    assert "FIX_SANC_01" not in donut_ids
    assert all(m["distance_m"] >= 15.0 for m in donut_matches)
