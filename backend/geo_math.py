import math
from typing import Any, Dict, List, Optional

# Mean radius of Earth in meters
EARTH_RADIUS_METERS = 6_371_000.0


def haversine_meters(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    """
    Calculate the great-circle distance between two points on Earth in meters
    using the Haversine formula.
    """
    phi1 = math.radians(lat1)
    phi2 = math.radians(lat2)
    delta_phi = math.radians(lat2 - lat1)
    delta_lambda = math.radians(lon2 - lon1)

    a = (
        math.sin(delta_phi / 2.0) ** 2
        + math.cos(phi1) * math.cos(phi2) * math.sin(delta_lambda / 2.0) ** 2
    )
    c = 2.0 * math.atan2(math.sqrt(a), math.sqrt(1.0 - a))

    return EARTH_RADIUS_METERS * c


def find_nearby_sanctuaries(
    lat: float,
    lon: float,
    max_radius_m: float = 500.0,
    min_radius_m: float = 0.0,
    sanctuaries: Optional[List[Dict[str, Any]]] = None,
    campus_id: Optional[str] = None,
) -> List[Dict[str, Any]]:
    """
    Find active safe havens within [min_radius_m, max_radius_m] sorted by distance.
    Never falls back to hardcoded campus coordinates: returns [] when sanctuaries is empty.
    """
    pool = sanctuaries or []
    results: List[Dict[str, Any]] = []

    for item in pool:
        if not item.get("is_active", True):
            continue
        if campus_id is not None and item.get("campus_id") != campus_id:
            continue

        distance = haversine_meters(lat, lon, item["latitude"], item["longitude"])
        if min_radius_m <= distance <= max_radius_m:
            matched = dict(item)
            matched["distance_m"] = round(distance, 1)
            results.append(matched)

    # Sort ascending by distance (closest first)
    results.sort(key=lambda x: x["distance_m"])
    return results
