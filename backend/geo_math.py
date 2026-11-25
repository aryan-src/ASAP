import math
from typing import List, Dict, Any, Optional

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


# Standard campus benchmark safe havens
STANDARD_SANCTUARIES: List[Dict[str, Any]] = [
    {
        "id": "SANC_01",
        "name": "24/7 Library Desk",
        "type": "study_hub",
        "latitude": 26.513200,
        "longitude": 80.233500,
        "contact_phone": "+919876543210",
        "is_active": True,
    },
    {
        "id": "SANC_02",
        "name": "Campus Health Center",
        "type": "medical",
        "latitude": 26.511000,
        "longitude": 80.231500,
        "contact_phone": "+919876543211",
        "is_active": True,
    },
    {
        "id": "SANC_03",
        "name": "Night Canteen",
        "type": "commercial",
        "latitude": 26.514500,
        "longitude": 80.234800,
        "contact_phone": "+919876543212",
        "is_active": True,
    },
    {
        "id": "SANC_04",
        "name": "Girls Hostel Security Booth",
        "type": "security_post",
        "latitude": 26.515500,
        "longitude": 80.231000,
        "contact_phone": "+919876543213",
        "is_active": True,
    },
    {
        "id": "SANC_05",
        "name": "Boys Hostel Security Gate",
        "type": "security_post",
        "latitude": 26.509000,
        "longitude": 80.236000,
        "contact_phone": "+919876543214",
        "is_active": True,
    },
    {
        "id": "SANC_06",
        "name": "Campus Main Gate Guardhouse",
        "type": "security_post",
        "latitude": 26.518500,
        "longitude": 80.238000,
        "contact_phone": "+919876543215",
        "is_active": True,
    },
]


def find_nearby_sanctuaries(
    lat: float,
    lon: float,
    max_radius_m: float = 500.0,
    min_radius_m: float = 0.0,
    sanctuaries: Optional[List[Dict[str, Any]]] = None,
) -> List[Dict[str, Any]]:
    """
    Find safe havens within [min_radius_m, max_radius_m] sorted by distance.
    Supports Donut Geofencing (e.g., min_radius_m=15.0 to exclude the victim's immediate spot).
    """
    pool = sanctuaries if sanctuaries is not None else STANDARD_SANCTUARIES
    results = []

    for item in pool:
        if not item.get("is_active", True):
            continue

        distance = haversine_meters(lat, lon, item["latitude"], item["longitude"])
        if min_radius_m <= distance <= max_radius_m:
            matched = dict(item)
            matched["distance_m"] = round(distance, 1)
            results.append(matched)

    # Sort ascending by distance (closest first)
    results.sort(key=lambda x: x["distance_m"])
    return results
