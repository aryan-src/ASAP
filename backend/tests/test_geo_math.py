import pytest
from backend.geo_math import (
    haversine_meters,
    find_nearby_sanctuaries,
    STANDARD_SANCTUARIES,
)

# Reference benchmark: Campus Center
CAMPUS_CENTER_LAT = 26.512300
CAMPUS_CENTER_LON = 80.232900


def test_same_point_returns_zero():
    """Two identical coordinates must yield 0 meters distance."""
    distance = haversine_meters(
        CAMPUS_CENTER_LAT, CAMPUS_CENTER_LON,
        CAMPUS_CENTER_LAT, CAMPUS_CENTER_LON
    )
    assert distance == pytest.approx(0.0, abs=0.01)


def test_known_distance_accuracy():
    """
    1 degree of latitude is roughly 111,139 meters.
    A shift of 0.001 degrees latitude (~111.1m) should be accurate within ±5m.
    """
    shifted_lat = CAMPUS_CENTER_LAT + 0.001000
    distance = haversine_meters(
        CAMPUS_CENTER_LAT, CAMPUS_CENTER_LON,
        shifted_lat, CAMPUS_CENTER_LON
    )
    expected_approx = 111.19
    assert abs(distance - expected_approx) < 5.0


def test_radius_500m_matching_and_exclusion():
    """
    From campus center:
    - Spots within 500m must be included (SANC_01 through SANC_05).
    - Spots outside 500m (SANC_06 Main Gate ~850m) must be excluded.
    """
    matches = find_nearby_sanctuaries(
        CAMPUS_CENTER_LAT,
        CAMPUS_CENTER_LON,
        max_radius_m=500.0,
        min_radius_m=0.0,
    )

    matched_ids = [m["id"] for m in matches]

    # Verify closest is the 24/7 Library Desk (~116m)
    assert matches[0]["id"] == "SANC_01"
    assert 100.0 <= matches[0]["distance_m"] <= 130.0

    # Main Gate (~850m) must NOT be in the results
    assert "SANC_06" not in matched_ids

    # All returned sanctuaries must be within 500m and sorted ascending
    distances = [m["distance_m"] for m in matches]
    assert all(d <= 500.0 for d in distances)
    assert distances == sorted(distances)


def test_donut_geofencing_15m_exclusion():
    """
    If a user is standing inside the 24/7 Library Desk (0m away),
    a 15m donut filter (min_radius_m=15.0) must exclude it so they
    are routed to an external haven instead of their current spot.
    """
    library_lat = 26.513200
    library_lon = 80.233500

    # Without donut filter: Library Desk is returned with ~0m distance
    all_matches = find_nearby_sanctuaries(
        library_lat, library_lon, max_radius_m=500.0, min_radius_m=0.0
    )
    assert all_matches[0]["id"] == "SANC_01"
    assert all_matches[0]["distance_m"] < 1.0

    # With 15m donut filter: Library Desk must be filtered out
    donut_matches = find_nearby_sanctuaries(
        library_lat, library_lon, max_radius_m=500.0, min_radius_m=15.0
    )
    donut_ids = [m["id"] for m in donut_matches]
    assert "SANC_01" not in donut_ids
    assert all(m["distance_m"] >= 15.0 for m in donut_matches)
