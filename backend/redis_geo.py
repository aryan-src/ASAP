import logging
import os
from typing import Any, Dict, List, Optional

import redis

from backend.env_loader import load_backend_env
from backend.geo_math import find_nearby_sanctuaries

# Load secrets from backend/.env (regardless of current working directory)
load_backend_env()

logger = logging.getLogger(__name__)

LEGACY_SANCTUARIES_GEO_KEY = "sanctuaries"


def sanctuaries_geo_key(campus_id: str) -> str:
    """Build the per-campus Redis GEO key (e.g., 'sanctuaries:lpu')."""
    cleaned = (campus_id or "").strip()
    if not cleaned:
        raise ValueError("campus_id is required for Redis GEO operations")
    return f"sanctuaries:{cleaned}"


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


def clear_campus_redis_keys(
    campus_id: str,
    client: Optional[redis.Redis] = None,
) -> int:
    """Delete both the per-campus GEO key and any legacy global 'sanctuaries' key."""
    redis_client = client or get_redis_client()
    if redis_client is None:
        return 0
    key = sanctuaries_geo_key(campus_id)
    try:
        return int(redis_client.delete(key, LEGACY_SANCTUARIES_GEO_KEY) or 0)
    except Exception as exc:
        logger.warning("Failed to clear Redis GEO keys for campus %s (%s).", campus_id, exc)
        return 0


def seed_sanctuaries_redis(
    campus_id: str,
    sanctuaries: List[Dict[str, Any]],
    client: Optional[redis.Redis] = None,
    replace: bool = False,
) -> int:
    """
    Seed active sanctuaries for a single campus into Upstash Redis GEO (`sanctuaries:{campus_id}`).
    CRITICAL: Redis GEOADD strictly requires (longitude, latitude, member_id) order!
    """
    try:
        redis_client = client or get_redis_client()
        if redis_client is None:
            return 0

        key = sanctuaries_geo_key(campus_id)
        if replace:
            redis_client.delete(key)

        values: List[Any] = []
        count = 0

        for item in sanctuaries:
            if not item.get("is_active", True):
                continue
            item_campus = item.get("campus_id")
            if item_campus is not None and item_campus != campus_id:
                continue
            # Longitude FIRST, then Latitude, then Sanctuary ID
            values.extend([float(item["longitude"]), float(item["latitude"]), str(item["id"])])
            count += 1

        if not values:
            return 0

        redis_client.geoadd(key, values)
        return count
    except Exception as exc:
        logger.warning(
            "Failed to seed Redis GEO for campus %s (%s); local Haversine remains active.",
            campus_id,
            exc,
        )
        return 0


def find_nearby_sanctuaries_redis(
    lat: float,
    lon: float,
    campus_id: str,
    max_radius_m: float = 500.0,
    min_radius_m: float = 0.0,
    sanctuary_lookup: Optional[Dict[str, Dict[str, Any]]] = None,
    client: Optional[redis.Redis] = None,
) -> List[Dict[str, Any]]:
    """
    Query Upstash Redis GEOSEARCH within max_radius_m on `sanctuaries:{campus_id}`.
    Falls back to pure-Python Haversine using the provided campus sanctuaries only.
    Never falls back to hardcoded built-in coordinates.
    """
    raw_map = sanctuary_lookup or {}
    scoped_map = {
        sid: meta
        for sid, meta in raw_map.items()
        if meta.get("is_active", True) and meta.get("campus_id") in (None, campus_id)
    }
    scoped_list = list(scoped_map.values())
    if not scoped_list:
        return []

    redis_client = client or get_redis_client()
    if redis_client is None:
        return find_nearby_sanctuaries(
            lat=lat,
            lon=lon,
            max_radius_m=max_radius_m,
            min_radius_m=min_radius_m,
            sanctuaries=scoped_list,
        )

    key = sanctuaries_geo_key(campus_id)

    try:
        # Auto-seed if the per-campus Redis GEO sorted set does not exist yet
        if redis_client.zcard(key) == 0:
            seed_sanctuaries_redis(
                campus_id=campus_id,
                sanctuaries=scoped_list,
                client=redis_client,
            )

        # CRITICAL: Pass longitude FIRST, latitude SECOND
        raw_results = redis_client.geosearch(
            key,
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

            meta = scoped_map.get(member_id)
            if not meta or not meta.get("is_active", True):
                continue

            matched.append(
                {
                    "id": member_id,
                    "campus_id": meta.get("campus_id", campus_id),
                    "name": meta.get("name", member_id),
                    "type": meta.get("type", "sanctuary"),
                    "latitude": float(coords[1]),
                    "longitude": float(coords[0]),
                    "distance_m": round(distance_m, 1),
                }
            )

        return matched

    except Exception as exc:
        logger.warning(
            "Redis GEO unavailable for campus %s (%s); falling back to local Haversine.",
            campus_id,
            exc,
        )
        return find_nearby_sanctuaries(
            lat=lat,
            lon=lon,
            max_radius_m=max_radius_m,
            min_radius_m=min_radius_m,
            sanctuaries=scoped_list,
        )


def check_redis_ready() -> str:
    """
    Lightweight readiness check for Upstash Redis connectivity.
    Returns coarse state ('mock', 'fallback', 'ok', or 'unavailable') without leaking URLs.
    """
    if _is_test_mock_mode():
        return "mock"
    client = get_redis_client()
    if client is None:
        return "fallback"
    try:
        return "ok" if bool(client.ping()) else "unavailable"
    except Exception as exc:
        logger.warning("Readiness Redis check failed (%s).", type(exc).__name__)
        return "unavailable"
