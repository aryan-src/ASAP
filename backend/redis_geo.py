import logging
import os
from typing import Any, Dict, List, Optional

import redis

from backend.env_loader import load_backend_env
from backend.geo_math import STANDARD_SANCTUARIES, find_nearby_sanctuaries

# Load secrets from backend/.env (regardless of current working directory)
load_backend_env()

logger = logging.getLogger(__name__)

SANCTUARIES_GEO_KEY = "sanctuaries"

# Quick lookup map of sanctuary metadata keyed by sanctuary ID
_DEFAULT_METADATA_MAP: Dict[str, Dict[str, Any]] = {
    item["id"]: item for item in STANDARD_SANCTUARIES
}


def _is_test_mock_mode() -> bool:
    return os.getenv("ASAP_USE_LOCAL_MOCK", "").strip().lower() in ("1", "true", "yes")


def get_redis_client() -> Optional[redis.Redis]:
    """
    Create an Upstash Redis client over TLS (rediss://).
    Returns None if running in isolated test mode or if URL is not configured.
    """
    if _is_test_mock_mode():
        return None

    redis_url = os.getenv("UPSTASH_REDIS_URL", "").strip().strip('"').strip("'")
    if not redis_url or "your_password" in redis_url or "your_endpoint" in redis_url:
        return None

    if "****" in redis_url:
        logger.warning(
            "UPSTASH_REDIS_URL contains masked asterisks (****). Copy the unmasked password from Upstash Console; falling back to local Haversine."
        )
        return None

    if not redis_url.startswith(("redis://", "rediss://", "unix://")):
        logger.warning(
            "UPSTASH_REDIS_URL does not start with rediss:// or redis://; falling back to local Haversine."
        )
        return None

    if redis_url.startswith("redis://") and "upstash.io" in redis_url:
        logger.warning(
            "Upstash requires TLS (rediss://); auto-upgrading redis:// to rediss:// for this session."
        )
        redis_url = "rediss://" + redis_url[len("redis://") :]

    return redis.from_url(
        redis_url,
        decode_responses=True,
        socket_connect_timeout=3,
        socket_timeout=3,
    )


def seed_sanctuaries_redis(
    sanctuaries: Optional[List[Dict[str, Any]]] = None,
    client: Optional[redis.Redis] = None,
) -> int:
    """
    Seed active sanctuaries into Upstash Redis GEO.
    CRITICAL: Redis GEOADD strictly requires (longitude, latitude, member_id) order!
    """
    try:
        redis_client = client or get_redis_client()
        if redis_client is None:
            return 0

        items = sanctuaries if sanctuaries is not None else STANDARD_SANCTUARIES
        values: List[Any] = []
        count = 0

        for item in items:
            if not item.get("is_active", True):
                continue
            # Longitude FIRST, then Latitude, then Sanctuary ID
            values.extend([float(item["longitude"]), float(item["latitude"]), str(item["id"])])
            count += 1

        if not values:
            return 0

        redis_client.geoadd(SANCTUARIES_GEO_KEY, values)
        return count
    except Exception as exc:
        logger.warning("Failed to seed Redis GEO (%s); local Haversine remains active.", exc)
        return 0


def find_nearby_sanctuaries_redis(
    lat: float,
    lon: float,
    max_radius_m: float = 500.0,
    min_radius_m: float = 0.0,
    sanctuary_lookup: Optional[Dict[str, Dict[str, Any]]] = None,
    client: Optional[redis.Redis] = None,
) -> List[Dict[str, Any]]:
    """
    Query Upstash Redis GEOSEARCH within max_radius_m (sorted closest-first).
    Falls back seamlessly to pure-Python Haversine (geo_math.py) if Redis is
    disabled, unconfigured, or unreachable.
    """
    redis_client = client or get_redis_client()
    if redis_client is None:
        return find_nearby_sanctuaries(
            lat=lat,
            lon=lon,
            max_radius_m=max_radius_m,
            min_radius_m=min_radius_m,
        )

    metadata_map = sanctuary_lookup if sanctuary_lookup is not None else _DEFAULT_METADATA_MAP

    try:
        # Auto-seed if the Redis GEO sorted set does not exist yet
        if redis_client.zcard(SANCTUARIES_GEO_KEY) == 0:
            seed_items = list(metadata_map.values())
            seed_sanctuaries_redis(sanctuaries=seed_items, client=redis_client)

        # CRITICAL: Pass longitude FIRST, latitude SECOND
        raw_results = redis_client.geosearch(
            SANCTUARIES_GEO_KEY,
            longitude=lon,
            latitude=lat,
            radius=max_radius_m,
            unit="m",
            sort="ASC",
            withdist=True,
            withcoord=True,
        )

        matched: List[Dict[str, Any]] = []
        for entry in raw_results:
            # Each entry is [member_id, distance_float, (res_lon, res_lat)]
            member_id = str(entry[0])
            distance_m = float(entry[1])
            coords = entry[2]  # (longitude, latitude)

            if distance_m < min_radius_m:
                continue

            meta = metadata_map.get(member_id, {})
            if not meta.get("is_active", True):
                continue

            matched.append(
                {
                    "id": member_id,
                    "name": meta.get("name", member_id),
                    "type": meta.get("type", "sanctuary"),
                    "latitude": float(coords[1]),
                    "longitude": float(coords[0]),
                    "distance_m": round(distance_m, 1),
                }
            )

        return matched

    except Exception as exc:
        logger.warning("Redis GEO unavailable (%s); falling back to local Haversine.", exc)
        return find_nearby_sanctuaries(
            lat=lat,
            lon=lon,
            max_radius_m=max_radius_m,
            min_radius_m=min_radius_m,
        )
