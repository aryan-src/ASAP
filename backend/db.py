import logging
import os
import secrets
import threading
from datetime import datetime, timezone
from typing import Any, Callable, Dict, List, Optional, Tuple

from supabase import Client, create_client

from backend.env_loader import load_backend_env
from backend.geo_math import haversine_meters

# Load secrets from backend/.env (regardless of current working directory)
load_backend_env()

logger = logging.getLogger(__name__)

STORAGE_BUCKET = "sos-audio"
SIGNED_AUDIO_URL_TTL_SECONDS = 600  # 10 minutes

# Obviously synthetic fixture campus used ONLY when ASAP_USE_LOCAL_MOCK=1
MOCK_CAMPUS_ID = "mock_campus"
MOCK_DEFAULT_CAMPUS: Dict[str, Any] = {
    "id": MOCK_CAMPUS_ID,
    "name": "Test Campus (mock)",
    "center_lat": 10.0,
    "center_lon": 10.0,
    "radius_m": 500.0,
    "min_radius_m": 0.0,
    "is_active": True,
}
MOCK_DEFAULT_SANCTUARIES: List[Dict[str, Any]] = [
    {
        "id": "MOCK_SANC_01",
        "campus_id": MOCK_CAMPUS_ID,
        "name": "Mock Library Haven",
        "type": "study_hub",
        "latitude": 10.0009,
        "longitude": 10.0006,
        "contact_phone": "+000000000001",
        "is_active": True,
    },
    {
        "id": "MOCK_SANC_02",
        "campus_id": MOCK_CAMPUS_ID,
        "name": "Mock Health Center",
        "type": "medical",
        "latitude": 9.9987,
        "longitude": 9.9986,
        "contact_phone": "+000000000002",
        "is_active": True,
    },
    {
        "id": "MOCK_SANC_03",
        "campus_id": MOCK_CAMPUS_ID,
        "name": "Mock Night Canteen",
        "type": "commercial",
        "latitude": 10.0022,
        "longitude": 10.0019,
        "contact_phone": "+000000000003",
        "is_active": True,
    },
    {
        "id": "MOCK_SANC_04",
        "campus_id": MOCK_CAMPUS_ID,
        "name": "Mock North Booth",
        "type": "security_post",
        "latitude": 10.0032,
        "longitude": 9.9981,
        "contact_phone": "+000000000004",
        "is_active": True,
    },
    {
        "id": "MOCK_SANC_05",
        "campus_id": MOCK_CAMPUS_ID,
        "name": "Mock South Gate",
        "type": "security_post",
        "latitude": 9.9969,
        "longitude": 10.0029,
        "contact_phone": "+000000000005",
        "is_active": True,
    },
    {
        "id": "MOCK_SANC_06",
        "campus_id": MOCK_CAMPUS_ID,
        "name": "Mock Far Perimeter Gate",
        "type": "security_post",
        "latitude": 10.0062,
        "longitude": 10.0051,
        "contact_phone": "+000000000006",
        "is_active": True,
    },
]

# Isolated in-memory fallback stores (used ONLY when ASAP_USE_LOCAL_MOCK=1)
local_campuses_db: Dict[str, Dict[str, Any]] = {}
local_sanctuaries_db: Dict[str, Dict[str, Any]] = {}
local_incidents_db: Dict[str, Dict[str, Any]] = {}
local_incident_events: List[Dict[str, Any]] = []
local_fcm_tokens: Dict[str, Dict[str, Any]] = {}
local_users_db: Dict[str, Dict[str, Any]] = {}
local_cancelled_client_sos: set[Tuple[str, str]] = set()
_local_lifecycle_lock = threading.RLock()

_supabase_client: Optional[Client] = None


def _is_test_mock_mode() -> bool:
    return os.getenv("ASAP_USE_LOCAL_MOCK", "").strip().lower() in ("1", "true", "yes")


def clear_local_mock_stores() -> None:
    """Clear all in-memory stores for isolated tests."""
    with _local_lifecycle_lock:
        local_campuses_db.clear()
        local_sanctuaries_db.clear()
        local_incidents_db.clear()
        local_incident_events.clear()
        local_fcm_tokens.clear()
        local_users_db.clear()
        local_cancelled_client_sos.clear()


def seed_mock_defaults() -> None:
    """Populate synthetic Test Campus (mock) data ONLY when ASAP_USE_LOCAL_MOCK is enabled."""
    if not _is_test_mock_mode():
        return
    local_campuses_db[MOCK_CAMPUS_ID] = dict(MOCK_DEFAULT_CAMPUS)
    for item in MOCK_DEFAULT_SANCTUARIES:
        local_sanctuaries_db[item["id"]] = dict(item)


def seed_mock_users(
    hash_fn: Callable[[str], str],
    offline_bundle_fn: Optional[Callable[..., Optional[str]]] = None,
) -> List[Dict[str, str]]:
    """
    Dev-only helper: seed in-memory ADM_01, GRD_01, and STU_101 on Test Campus (mock)
    with random one-time credentials. Refuses to run unless ASAP_USE_LOCAL_MOCK=1.
    """
    if not _is_test_mock_mode():
        raise RuntimeError(
            "ASAP_MOCK_SEED_USERS cannot be enabled unless ASAP_USE_LOCAL_MOCK=1."
        )

    seed_mock_defaults()
    specs = [
        {"user_id": "ADM_01", "full_name": "Mock Security Admin", "role": "admin", "campus_id": None},
        {"user_id": "GRD_01", "full_name": "Mock Campus Guard 01", "role": "guard", "campus_id": MOCK_CAMPUS_ID},
        {"user_id": "STU_101", "full_name": "Mock Student 101", "role": "student", "campus_id": MOCK_CAMPUS_ID},
    ]

    created: List[Dict[str, str]] = []
    for spec in specs:
        uid = spec["user_id"]
        if uid in local_users_db:
            continue

        password = secrets.token_urlsafe(12)
        real_pin_hash = None
        duress_pin_hash = None
        entry: Dict[str, str] = {
            "user_id": uid,
            "role": spec["role"],
            "campus_id": str(spec["campus_id"] or "cross-campus"),
            "password": password,
        }

        if spec["role"] == "student":
            real_pin = f"{secrets.randbelow(10000):04d}"
            duress_pin = f"{secrets.randbelow(10000):04d}"
            while duress_pin == real_pin:
                duress_pin = f"{secrets.randbelow(10000):04d}"
            real_pin_hash = hash_fn(real_pin)
            duress_pin_hash = hash_fn(duress_pin)
            entry["real_pin"] = real_pin
            entry["duress_pin"] = duress_pin
            offline_bundle = (
                offline_bundle_fn(uid, real_pin=real_pin, duress_pin=duress_pin)
                if offline_bundle_fn is not None
                else None
            )
        else:
            offline_bundle = None

        upsert_user(
            campus_reg_id=uid,
            full_name=spec["full_name"],
            role=spec["role"],
            campus_id=spec["campus_id"],
            password_hash=hash_fn(password),
            real_pin_hash=real_pin_hash,
            duress_pin_hash=duress_pin_hash,
            offline_pin_bundle=offline_bundle,
        )
        created.append(entry)

    return created


def get_supabase_client() -> Optional[Client]:
    """
    Return a cached Supabase client using the backend service_role key.
    Returns None in isolated test mode or if credentials are not configured.
    """
    global _supabase_client
    if _is_test_mock_mode():
        return None

    if _supabase_client is not None:
        return _supabase_client

    url = os.getenv("SUPABASE_URL", "").strip()
    key = os.getenv("SUPABASE_SERVICE_ROLE_KEY", "").strip()
    if not url or not key or "your-project-id" in url or "your_supabase" in key:
        return None

    _supabase_client = create_client(url, key)
    return _supabase_client


def list_campuses(active_only: bool = True) -> List[Dict[str, Any]]:
    """List campuses from Supabase (or local_campuses_db in mock mode). Never returns built-in prod coords."""
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return []
        items = [
            dict(c)
            for c in local_campuses_db.values()
            if not active_only or c.get("is_active", True)
        ]
        items.sort(key=lambda c: c["id"])
        return items

    try:
        query = client.table("campuses").select("*")
        if active_only:
            query = query.eq("is_active", True)
        resp = query.order("id", desc=False).execute()
        return list(resp.data or [])
    except Exception as exc:
        logger.error("Failed to list campuses from Supabase: %s", exc, exc_info=True)
        return []


def get_campus(campus_id: str) -> Optional[Dict[str, Any]]:
    """Fetch a single campus config by id."""
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return None
        row = local_campuses_db.get(campus_id)
        return dict(row) if row is not None else None

    try:
        resp = client.table("campuses").select("*").eq("id", campus_id).limit(1).execute()
        return resp.data[0] if resp.data else None
    except Exception as exc:
        logger.error("Failed to load campus %s from Supabase: %s", campus_id, exc, exc_info=True)
        return None


def upsert_campus(campus_data: Dict[str, Any]) -> Dict[str, Any]:
    """Create or update a campus row."""
    campus_id = campus_data["id"]
    payload = {
        "id": campus_id,
        "name": campus_data["name"],
        "center_lat": float(campus_data["center_lat"]),
        "center_lon": float(campus_data["center_lon"]),
        "radius_m": float(campus_data.get("radius_m", 500.0)),
        "min_radius_m": float(campus_data.get("min_radius_m", 0.0)),
        "is_active": bool(campus_data.get("is_active", True)),
    }

    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            raise RuntimeError("Supabase client is not configured.")
        local_campuses_db[campus_id] = dict(payload)
        return dict(payload)

    existing = client.table("campuses").select("id").eq("id", campus_id).limit(1).execute()
    if existing.data:
        client.table("campuses").update(payload).eq("id", campus_id).execute()
    else:
        client.table("campuses").insert(payload).execute()
    return payload


def get_sanctuaries_map(
    campus_id: Optional[str] = None,
    active_only: bool = True,
) -> Dict[str, Dict[str, Any]]:
    """
    Fetch sanctuaries from Supabase (or local mock store when ASAP_USE_LOCAL_MOCK=1).
    In real mode, returns {} on empty DB or errors (never falls back to hardcoded coords).
    """
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return {}
        return {
            sid: dict(s)
            for sid, s in local_sanctuaries_db.items()
            if (not active_only or s.get("is_active", True))
            and (campus_id is None or s.get("campus_id") == campus_id)
        }

    try:
        query = client.table("sanctuaries").select("*")
        if active_only:
            query = query.eq("is_active", True)
        if campus_id is not None:
            query = query.eq("campus_id", campus_id)
        resp = query.execute()
        rows = resp.data or []
        return {row["id"]: row for row in rows}
    except Exception as exc:
        logger.error("Failed to load sanctuaries from Supabase: %s", exc, exc_info=True)
        return {}


def sync_campus_sanctuaries(
    campus_id: str,
    sanctuaries: List[Dict[str, Any]],
) -> Dict[str, int]:
    """
    Idempotently upsert sanctuaries for a campus and deactivate removed entries
    that belong to the same campus without breaking incident FKs.
    """
    incoming_ids = {str(item["id"]) for item in sanctuaries}
    client = get_supabase_client()

    if client is None:
        if not _is_test_mock_mode():
            raise RuntimeError("Supabase client is not configured.")
        for sid in incoming_ids:
            existing = local_sanctuaries_db.get(sid)
            if existing and existing.get("campus_id") not in (None, campus_id):
                raise ValueError(
                    f"Sanctuary id '{sid}' already belongs to campus '{existing.get('campus_id')}'."
                )

        deactivated = 0
        for sid, row in list(local_sanctuaries_db.items()):
            if row.get("campus_id") == campus_id and sid not in incoming_ids and row.get("is_active", True):
                row["is_active"] = False
                deactivated += 1

        for item in sanctuaries:
            sid = str(item["id"])
            existing = local_sanctuaries_db.get(sid, {})
            local_sanctuaries_db[sid] = {
                "id": sid,
                "campus_id": campus_id,
                "name": item["name"],
                "type": item.get("type", "security_post"),
                "latitude": float(item["latitude"]),
                "longitude": float(item["longitude"]),
                "contact_phone": item.get("contact_phone"),
                "fcm_token": existing.get("fcm_token"),
                "is_active": bool(item.get("is_active", True)),
            }

        return {"upserted": len(sanctuaries), "deactivated": deactivated}

    # Check ID ownership collisions across campuses
    if incoming_ids:
        collision_resp = (
            client.table("sanctuaries")
            .select("id, campus_id")
            .in_("id", list(incoming_ids))
            .execute()
        )
        for row in collision_resp.data or []:
            if row.get("campus_id") not in (None, campus_id):
                raise ValueError(
                    f"Sanctuary id '{row['id']}' already belongs to campus '{row.get('campus_id')}'."
                )

    existing_campus_resp = (
        client.table("sanctuaries")
        .select("id, is_active")
        .eq("campus_id", campus_id)
        .execute()
    )
    stale_ids = [
        row["id"]
        for row in (existing_campus_resp.data or [])
        if row["id"] not in incoming_ids and row.get("is_active", True)
    ]
    if stale_ids:
        client.table("sanctuaries").update({"is_active": False}).in_("id", stale_ids).execute()

    if sanctuaries:
        rows = [
            {
                "id": str(item["id"]),
                "campus_id": campus_id,
                "name": item["name"],
                "type": item.get("type", "security_post"),
                "latitude": float(item["latitude"]),
                "longitude": float(item["longitude"]),
                "contact_phone": item.get("contact_phone"),
                "is_active": bool(item.get("is_active", True)),
            }
            for item in sanctuaries
        ]
        client.table("sanctuaries").upsert(rows, on_conflict="id").execute()

    return {"upserted": len(sanctuaries), "deactivated": len(stale_ids)}


def get_user_by_reg_id(campus_reg_id: str) -> Optional[Dict[str, Any]]:
    """Look up user profile, role, campus_id, and credential hashes by campus_reg_id."""
    client = get_supabase_client()
    if client is not None:
        try:
            resp = (
                client.table("users")
                .select(
                    "campus_reg_id, full_name, role, campus_id, "
                    "password_hash, real_pin_hash, duress_pin_hash, offline_pin_bundle"
                )
                .eq("campus_reg_id", campus_reg_id)
                .limit(1)
                .execute()
            )
            if resp.data:
                return resp.data[0]
            return None
        except Exception as exc:
            logger.error("Supabase user lookup failed: %s", exc, exc_info=True)
            return None

    if not _is_test_mock_mode():
        return None
    user = local_users_db.get(campus_reg_id)
    return dict(user) if user is not None else None


def upsert_user(
    campus_reg_id: str,
    full_name: str,
    role: str,
    password_hash: str,
    campus_id: Optional[str] = None,
    real_pin_hash: Optional[str] = None,
    duress_pin_hash: Optional[str] = None,
    offline_pin_bundle: Optional[str] = None,
) -> Dict[str, Any]:
    """Create or update a user with hashed credentials (never plaintext PINs)."""
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            raise RuntimeError("Supabase client is not configured.")
        existing = local_users_db.get(campus_reg_id, {})
        record = {
            "campus_reg_id": campus_reg_id,
            "full_name": full_name,
            "role": role,
            "campus_id": campus_id,
            "password_hash": password_hash,
            "real_pin_hash": real_pin_hash,
            "duress_pin_hash": duress_pin_hash,
            "offline_pin_bundle": (
                offline_pin_bundle
                if offline_pin_bundle is not None
                else existing.get("offline_pin_bundle")
            ),
            "fcm_token": existing.get("fcm_token"),
        }
        local_users_db[campus_reg_id] = record
        return dict(record)

    payload: Dict[str, Any] = {
        "campus_reg_id": campus_reg_id,
        "full_name": full_name,
        "role": role,
        "campus_id": campus_id,
        "password_hash": password_hash,
        "real_pin_hash": real_pin_hash,
        "duress_pin_hash": duress_pin_hash,
    }
    if offline_pin_bundle is not None:
        payload["offline_pin_bundle"] = offline_pin_bundle
    try:
        existing = (
            client.table("users")
            .select("campus_reg_id")
            .eq("campus_reg_id", campus_reg_id)
            .limit(1)
            .execute()
        )
        if existing.data:
            client.table("users").update(payload).eq("campus_reg_id", campus_reg_id).execute()
        else:
            client.table("users").insert(payload).execute()
        return payload
    except Exception as exc:
        logger.error("Failed to upsert user %s: %s", campus_reg_id, exc, exc_info=True)
        raise


def update_user_offline_pin_bundle(
    campus_reg_id: str,
    offline_pin_bundle: str,
) -> None:
    """Persist a student's salted PBKDF2 offline PIN verifier bundle."""
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return
        with _local_lifecycle_lock:
            user = local_users_db.get(campus_reg_id)
            if user is not None:
                user["offline_pin_bundle"] = offline_pin_bundle
        return

    try:
        client.table("users").update(
            {"offline_pin_bundle": offline_pin_bundle}
        ).eq("campus_reg_id", campus_reg_id).execute()
    except Exception as exc:
        logger.warning(
            "Failed to persist offline_pin_bundle for %s: %s",
            campus_reg_id,
            exc,
        )


def upsert_user_fcm_token(
    campus_reg_id: str,
    fcm_token: str,
) -> Optional[Dict[str, Any]]:
    """
    Update an existing user's FCM push token in Supabase users (or local mock),
    clearing the same token from any other user row so one token belongs to at
    most one user. Returns None if the user does not exist.
    """
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return None
        user = local_users_db.get(campus_reg_id)
        if user is None:
            return None
        for other_id, other_user in local_users_db.items():
            if other_id != campus_reg_id and other_user.get("fcm_token") == fcm_token:
                other_user["fcm_token"] = None
        for other_id in list(local_fcm_tokens.keys()):
            if (
                other_id != campus_reg_id
                and local_fcm_tokens[other_id].get("fcm_token") == fcm_token
            ):
                del local_fcm_tokens[other_id]
        user["fcm_token"] = fcm_token
        record = {
            "campus_reg_id": campus_reg_id,
            "full_name": user.get("full_name", ""),
            "role": user["role"],
            "campus_id": user.get("campus_id"),
            "fcm_token": fcm_token,
        }
        local_fcm_tokens[campus_reg_id] = record
        return record

    try:
        existing = (
            client.table("users")
            .select("campus_reg_id, full_name, role, campus_id")
            .eq("campus_reg_id", campus_reg_id)
            .limit(1)
            .execute()
        )
        if not existing.data:
            return None

        user_row = existing.data[0]
        client.table("users").update({"fcm_token": None}).eq(
            "fcm_token", fcm_token
        ).neq("campus_reg_id", campus_reg_id).execute()
        client.table("users").update({"fcm_token": fcm_token}).eq(
            "campus_reg_id", campus_reg_id
        ).execute()
        logger.info("Registered FCM token for %s (%s)", campus_reg_id, user_row["role"])
        return {
            "campus_reg_id": campus_reg_id,
            "role": user_row["role"],
            "campus_id": user_row.get("campus_id"),
            "fcm_token": fcm_token,
        }
    except Exception as exc:
        logger.error("Failed to save FCM token for %s: %s", campus_reg_id, exc, exc_info=True)
        raise


def clear_user_fcm_token(campus_reg_id: str) -> Optional[Dict[str, Any]]:
    """
    Clear an existing user's FCM token (users.fcm_token = NULL / None).
    Returns None if the user does not exist; idempotent if already cleared.
    """
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return None
        user = local_users_db.get(campus_reg_id)
        if user is None:
            return None
        user["fcm_token"] = None
        local_fcm_tokens.pop(campus_reg_id, None)
        return {
            "campus_reg_id": campus_reg_id,
            "role": user["role"],
            "campus_id": user.get("campus_id"),
        }

    try:
        existing = (
            client.table("users")
            .select("campus_reg_id, role, campus_id")
            .eq("campus_reg_id", campus_reg_id)
            .limit(1)
            .execute()
        )
        if not existing.data:
            return None

        user_row = existing.data[0]
        client.table("users").update({"fcm_token": None}).eq(
            "campus_reg_id", campus_reg_id
        ).execute()
        logger.info("Cleared FCM token for %s (%s)", campus_reg_id, user_row["role"])
        return {
            "campus_reg_id": campus_reg_id,
            "role": user_row["role"],
            "campus_id": user_row.get("campus_id"),
        }
    except Exception as exc:
        logger.error("Failed to clear FCM token for %s: %s", campus_reg_id, exc, exc_info=True)
        raise


def get_responder_fcm_tokens(campus_id: Optional[str] = None) -> List[str]:
    """
    Fetch active guard & safe-haven FCM tokens for emergency wake alerts,
    strictly scoped to campus_id when provided.
    """
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return []
        tokens = [
            entry["fcm_token"]
            for entry in local_fcm_tokens.values()
            if entry.get("role") in ("guard", "sanctuary_hub")
            and entry.get("fcm_token")
            and (campus_id is None or entry.get("campus_id") == campus_id)
        ]
        for sanc in local_sanctuaries_db.values():
            if (
                sanc.get("is_active", True)
                and sanc.get("fcm_token")
                and (campus_id is None or sanc.get("campus_id") == campus_id)
            ):
                tokens.append(sanc["fcm_token"])
        return list(dict.fromkeys(tokens))

    tokens = []
    try:
        users_query = (
            client.table("users")
            .select("fcm_token")
            .in_("role", ["guard", "sanctuary_hub"])
            .not_.is_("fcm_token", "null")
        )
        if campus_id is not None:
            users_query = users_query.eq("campus_id", campus_id)
        users_resp = users_query.execute()
        for row in users_resp.data or []:
            if row.get("fcm_token"):
                tokens.append(row["fcm_token"])

        sanc_query = (
            client.table("sanctuaries")
            .select("fcm_token")
            .eq("is_active", True)
            .not_.is_("fcm_token", "null")
        )
        if campus_id is not None:
            sanc_query = sanc_query.eq("campus_id", campus_id)
        sanc_resp = sanc_query.execute()
        for row in sanc_resp.data or []:
            if row.get("fcm_token"):
                tokens.append(row["fcm_token"])
    except Exception as exc:
        logger.error("Failed to fetch responder FCM tokens: %s", exc, exc_info=True)

    return list(dict.fromkeys(tokens))


def append_incident_event(
    *,
    incident_id: str,
    event_type: str,
    actor_id: str,
    actor_role: str,
    metadata: Optional[Dict[str, Any]] = None,
    created_at: Optional[str] = None,
) -> Dict[str, Any]:
    """Append an immutable lifecycle event row to incident_events (or local mock)."""
    event_row = {
        "incident_id": incident_id,
        "event_type": event_type,
        "actor_id": actor_id,
        "actor_role": actor_role,
        "metadata": dict(metadata or {}),
        "created_at": created_at or datetime.now(timezone.utc).isoformat(),
    }
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            raise RuntimeError("Supabase client is not configured.")
        with _local_lifecycle_lock:
            local_incident_events.append(event_row)
        return event_row

    client.table("incident_events").insert(event_row).execute()
    return event_row


def get_incident_events(incident_id: str) -> List[Dict[str, Any]]:
    """Return ordered append-only lifecycle events for an incident."""
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return []
        with _local_lifecycle_lock:
            return [dict(e) for e in local_incident_events if e["incident_id"] == incident_id]

    resp = (
        client.table("incident_events")
        .select("incident_id, event_type, actor_id, actor_role, metadata, created_at")
        .eq("incident_id", incident_id)
        .order("created_at", desc=False)
        .execute()
    )
    return list(resp.data or [])


def _build_nearest_haven_summary(
    row: Dict[str, Any],
    sanc_map: Dict[str, Dict[str, Any]],
) -> Optional[Dict[str, Any]]:
    lat = row.get("latitude")
    lon = row.get("longitude")
    sanc_id = row.get("nearest_sanctuary_id")
    if not sanc_id or sanc_id not in sanc_map or lat is None or lon is None:
        return None
    s = sanc_map[sanc_id]
    dist = haversine_meters(lat, lon, s["latitude"], s["longitude"])
    return {
        "id": s["id"],
        "name": s["name"],
        "distance_m": round(dist, 1),
        "latitude": s["latitude"],
        "longitude": s["longitude"],
    }


def is_client_sos_cancelled(student_id: str, client_sos_id: str) -> bool:
    """Return True if a real-PIN cancel tombstone exists for (student_id, client_sos_id)."""
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return False
        with _local_lifecycle_lock:
            return (student_id, client_sos_id) in local_cancelled_client_sos

    resp = (
        client.table("cancelled_client_sos")
        .select("client_sos_id")
        .eq("user_id", student_id)
        .eq("client_sos_id", client_sos_id)
        .limit(1)
        .execute()
    )
    return bool(resp.data)


def record_cancelled_client_sos(student_id: str, client_sos_id: str) -> None:
    """Record a real-PIN cancel tombstone so delayed trigger retries cannot resurrect it."""
    ts = datetime.now(timezone.utc).isoformat()
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            raise RuntimeError("Supabase client is not configured.")
        with _local_lifecycle_lock:
            local_cancelled_client_sos.add((student_id, client_sos_id))
        return

    client.table("cancelled_client_sos").upsert(
        {
            "user_id": student_id,
            "client_sos_id": client_sos_id,
            "cancelled_at": ts,
        },
        on_conflict="user_id,client_sos_id",
    ).execute()


def get_incident_by_client_sos_id(
    student_id: str,
    client_sos_id: str,
) -> Optional[Dict[str, Any]]:
    """Look up an incident by (user_id, client_sos_id) for idempotency / offline cancel."""
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return None
        with _local_lifecycle_lock:
            for inc in local_incidents_db.values():
                if (
                    inc.get("user_id") == student_id
                    and inc.get("client_sos_id") == client_sos_id
                ):
                    return _normalize_incident_id_key(inc)
            return None

    resp = (
        client.table("incidents")
        .select("*")
        .eq("user_id", student_id)
        .eq("client_sos_id", client_sos_id)
        .limit(1)
        .execute()
    )
    if not resp.data:
        return None
    row = _normalize_incident_id_key(resp.data[0])
    if row.get("nearest_haven") is None and row.get("nearest_sanctuary_id"):
        sanc_map = get_sanctuaries_map(
            campus_id=row.get("campus_id"),
            active_only=False,
        )
        row["nearest_haven"] = _build_nearest_haven_summary(row, sanc_map)
    return row


def create_incident(incident_record: Dict[str, Any]) -> Tuple[Dict[str, Any], bool]:
    """
    Persist a newly triggered SOS incident and initial event to PostgreSQL or mock.
    Returns (incident_record, created) so concurrent idempotent retries with the same
    (user_id, client_sos_id) resolve to the existing incident without duplicating.
    """
    incident_record.setdefault("lifecycle_state", "triggered")
    incident_record.setdefault("acknowledged_by", None)
    incident_record.setdefault("acknowledged_at", None)
    incident_record.setdefault("responding_by", None)
    incident_record.setdefault("responding_at", None)
    incident_record.setdefault("resolved_by", None)
    incident_record.setdefault("resolved_at", None)
    incident_record.setdefault("resolved_outcome", None)
    incident_record.setdefault("resolved_note", None)

    client_sos_id = incident_record.get("client_sos_id")

    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            raise RuntimeError("Supabase client is not configured.")
        logger.warning(
            "Supabase client inactive; saving incident %s to local memory only.",
            incident_record["incident_id"],
        )
        with _local_lifecycle_lock:
            if client_sos_id:
                for existing in local_incidents_db.values():
                    if (
                        existing.get("user_id") == incident_record["user_id"]
                        and existing.get("client_sos_id") == client_sos_id
                    ):
                        return _normalize_incident_id_key(existing), False
            local_incidents_db[incident_record["incident_id"]] = incident_record
            local_incident_events.append(
                {
                    "incident_id": incident_record["incident_id"],
                    "event_type": "triggered",
                    "actor_id": incident_record["user_id"],
                    "actor_role": "student",
                    "metadata": {"is_duress": bool(incident_record.get("is_duress", False))},
                    "created_at": incident_record["created_at"],
                }
            )
        return _normalize_incident_id_key(incident_record), True

    nearest = incident_record.get("nearest_haven")
    row = {
        "id": incident_record["incident_id"],
        "user_id": incident_record["user_id"],
        "client_sos_id": client_sos_id,
        "campus_id": incident_record.get("campus_id"),
        "latitude": incident_record.get("latitude"),
        "longitude": incident_record.get("longitude"),
        "location_status": incident_record.get("location_status", "live"),
        "location_source": incident_record.get("location_source"),
        "location_age_seconds": incident_record.get("location_age_seconds"),
        "location_accuracy_m": incident_record.get("location_accuracy_m"),
        "battery_level": incident_record.get("battery_level"),
        "is_duress": incident_record.get("is_duress", False),
        "status": incident_record["status"],
        "lifecycle_state": incident_record["lifecycle_state"],
        "visual_otp_color": incident_record["visual_otp_color"],
        "visual_otp_code": incident_record["visual_otp_code"],
        "nearest_sanctuary_id": nearest["id"] if nearest else None,
        "created_at": incident_record["created_at"],
    }
    try:
        client.table("incidents").insert(row).execute()
        append_incident_event(
            incident_id=row["id"],
            event_type="triggered",
            actor_id=row["user_id"],
            actor_role="student",
            metadata={"is_duress": bool(row["is_duress"])},
            created_at=row["created_at"],
        )
        logger.info("Persisted incident %s to Supabase PostgreSQL.", row["id"])
        return _normalize_incident_id_key(incident_record), True
    except Exception as exc:
        err_text = str(exc).lower()
        err_code = getattr(exc, "code", None)
        if client_sos_id and (err_code == "23505" or "23505" in err_text or "duplicate key" in err_text):
            existing = get_incident_by_client_sos_id(incident_record["user_id"], client_sos_id)
            if existing is not None:
                return existing, False
        logger.error("Supabase incident insert failed for %s: %s", row["id"], exc, exc_info=True)
        raise


def get_incident(incident_id: str) -> Optional[Dict[str, Any]]:
    """Check if an incident exists and return its record."""
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return None
        with _local_lifecycle_lock:
            inc = local_incidents_db.get(incident_id)
            return dict(inc) if inc is not None else None

    resp = client.table("incidents").select("*").eq("id", incident_id).limit(1).execute()
    return resp.data[0] if resp.data else None


def _normalize_incident_id_key(row: Dict[str, Any]) -> Dict[str, Any]:
    out = dict(row)
    if "incident_id" not in out and "id" in out:
        out["incident_id"] = out["id"]
    out.setdefault("lifecycle_state", "triggered")
    return out


def _transition_incident_conditional(
    *,
    incident_id: str,
    expected_lifecycle_state: str,
    updates: Dict[str, Any],
    event_type: str,
    actor_id: str,
    actor_role: str,
    event_metadata_fn: Optional[Callable[[Dict[str, Any]], Dict[str, Any]]] = None,
    now_iso: str,
) -> Tuple[Optional[Dict[str, Any]], str]:
    """
    Atomically transition an active incident from [expected_lifecycle_state] to
    a new lifecycle state. Returns (incident_row, outcome_tag) where outcome_tag
    is 'ok', 'conflict', or 'not_found'.
    """
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            raise RuntimeError("Supabase client is not configured.")
        with _local_lifecycle_lock:
            inc = local_incidents_db.get(incident_id)
            if inc is None:
                return None, "not_found"
            cur_state = inc.get("lifecycle_state", "triggered")
            cur_status = inc.get("status", "ACTIVE")
            if (
                cur_state != expected_lifecycle_state
                or cur_status not in ("ACTIVE", "DURESS_ACTIVE")
            ):
                return _normalize_incident_id_key(inc), "conflict"

            inc.update(updates)
            metadata = event_metadata_fn(inc) if event_metadata_fn else {}
            local_incident_events.append(
                {
                    "incident_id": incident_id,
                    "event_type": event_type,
                    "actor_id": actor_id,
                    "actor_role": actor_role,
                    "metadata": metadata,
                    "created_at": now_iso,
                }
            )
            return _normalize_incident_id_key(inc), "ok"

    # Real Supabase Postgres: single conditional UPDATE acquires row lock so
    # two simultaneous calls serialize cleanly and only the first updates a row.
    resp = (
        client.table("incidents")
        .update(updates)
        .eq("id", incident_id)
        .eq("lifecycle_state", expected_lifecycle_state)
        .in_("status", ["ACTIVE", "DURESS_ACTIVE"])
        .execute()
    )
    if resp.data:
        updated = _normalize_incident_id_key(resp.data[0])
        metadata = event_metadata_fn(updated) if event_metadata_fn else {}
        append_incident_event(
            incident_id=incident_id,
            event_type=event_type,
            actor_id=actor_id,
            actor_role=actor_role,
            metadata=metadata,
            created_at=now_iso,
        )
        return updated, "ok"

    current = get_incident(incident_id)
    if current is None:
        return None, "not_found"
    return _normalize_incident_id_key(current), "conflict"


def acknowledge_incident(
    incident_id: str,
    *,
    actor_id: str,
    actor_role: str,
    now_iso: Optional[str] = None,
) -> Tuple[Optional[Dict[str, Any]], str]:
    ts = now_iso or datetime.now(timezone.utc).isoformat()
    return _transition_incident_conditional(
        incident_id=incident_id,
        expected_lifecycle_state="triggered",
        updates={
            "lifecycle_state": "acknowledged",
            "acknowledged_by": actor_id,
            "acknowledged_at": ts,
        },
        event_type="acknowledged",
        actor_id=actor_id,
        actor_role=actor_role,
        now_iso=ts,
    )


def mark_incident_responding(
    incident_id: str,
    *,
    actor_id: str,
    actor_role: str,
    now_iso: Optional[str] = None,
) -> Tuple[Optional[Dict[str, Any]], str]:
    ts = now_iso or datetime.now(timezone.utc).isoformat()
    return _transition_incident_conditional(
        incident_id=incident_id,
        expected_lifecycle_state="acknowledged",
        updates={
            "lifecycle_state": "responding",
            "responding_by": actor_id,
            "responding_at": ts,
        },
        event_type="responding",
        actor_id=actor_id,
        actor_role=actor_role,
        event_metadata_fn=lambda row: {
            "is_original_handler": row.get("acknowledged_by") == actor_id,
            "acknowledged_by": row.get("acknowledged_by"),
        },
        now_iso=ts,
    )


def resolve_incident(
    incident_id: str,
    *,
    actor_id: str,
    actor_role: str,
    outcome: str,
    note: Optional[str],
    now_iso: Optional[str] = None,
) -> Tuple[Optional[Dict[str, Any]], str]:
    ts = now_iso or datetime.now(timezone.utc).isoformat()
    clean_note = note.strip() if note and note.strip() else None
    return _transition_incident_conditional(
        incident_id=incident_id,
        expected_lifecycle_state="responding",
        updates={
            "lifecycle_state": "resolved",
            "status": "RESOLVED",
            "resolved_by": actor_id,
            "resolved_at": ts,
            "resolved_outcome": outcome,
            "resolved_note": clean_note,
        },
        event_type="resolved",
        actor_id=actor_id,
        actor_role=actor_role,
        event_metadata_fn=lambda row: {
            "outcome": outcome,
            **({"note": clean_note} if clean_note else {}),
            "is_original_handler": row.get("acknowledged_by") == actor_id,
            "acknowledged_by": row.get("acknowledged_by"),
        },
        now_iso=ts,
    )


def cancel_incident_by_student(
    incident_id: str,
    *,
    student_id: str,
    is_duress: bool,
    now_iso: Optional[str] = None,
) -> Tuple[Optional[Dict[str, Any]], bool]:
    """
    Apply real-PIN cancel (transitions any non-resolved incident to resolved/student_cancelled)
    or duress-PIN mark (sets is_duress=True internally while leaving guard lifecycle_state,
    acknowledged_by, responding_*, and resolved state completely untouched).
    Returns (incident_row, should_notify_guards_cancelled).
    """
    ts = now_iso or datetime.now(timezone.utc).isoformat()
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            raise RuntimeError("Supabase client is not configured.")
        with _local_lifecycle_lock:
            inc = local_incidents_db.get(incident_id)
            if inc is None:
                return None, False
            if is_duress:
                inc["is_duress"] = True
                local_incident_events.append(
                    {
                        "incident_id": incident_id,
                        "event_type": "duress_pin_entered",
                        "actor_id": student_id,
                        "actor_role": "student",
                        "metadata": {},
                        "created_at": ts,
                    }
                )
                return _normalize_incident_id_key(inc), False

            if (
                inc.get("lifecycle_state") == "resolved"
                or inc.get("status") in ("RESOLVED", "CANCELLED")
            ):
                return _normalize_incident_id_key(inc), False

            inc.update(
                {
                    "lifecycle_state": "resolved",
                    "status": "RESOLVED",
                    "resolved_by": student_id,
                    "resolved_at": ts,
                    "resolved_outcome": "student_cancelled",
                }
            )
            local_incident_events.append(
                {
                    "incident_id": incident_id,
                    "event_type": "student_cancelled",
                    "actor_id": student_id,
                    "actor_role": "student",
                    "metadata": {"outcome": "student_cancelled"},
                    "created_at": ts,
                }
            )
            return _normalize_incident_id_key(inc), True

    if is_duress:
        client.table("incidents").update({"is_duress": True}).eq("id", incident_id).execute()
        append_incident_event(
            incident_id=incident_id,
            event_type="duress_pin_entered",
            actor_id=student_id,
            actor_role="student",
            metadata={},
            created_at=ts,
        )
        cur = get_incident(incident_id)
        return (_normalize_incident_id_key(cur) if cur else None), False

    resp = (
        client.table("incidents")
        .update(
            {
                "lifecycle_state": "resolved",
                "status": "RESOLVED",
                "resolved_by": student_id,
                "resolved_at": ts,
                "resolved_outcome": "student_cancelled",
            }
        )
        .eq("id", incident_id)
        .neq("lifecycle_state", "resolved")
        .in_("status", ["ACTIVE", "DURESS_ACTIVE"])
        .execute()
    )
    if resp.data:
        append_incident_event(
            incident_id=incident_id,
            event_type="student_cancelled",
            actor_id=student_id,
            actor_role="student",
            metadata={"outcome": "student_cancelled"},
            created_at=ts,
        )
        return _normalize_incident_id_key(resp.data[0]), True

    cur = get_incident(incident_id)
    return (_normalize_incident_id_key(cur) if cur else None), False


def update_incident_status(
    incident_id: str,
    new_status: str,
    is_duress: Optional[bool] = None,
) -> None:
    """Update an incident's status (and optional is_duress flag) in PostgreSQL or memory."""
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            raise RuntimeError("Supabase client is not configured.")
        if incident_id in local_incidents_db:
            local_incidents_db[incident_id]["status"] = new_status
            if is_duress is not None:
                local_incidents_db[incident_id]["is_duress"] = is_duress
        return

    updates: Dict[str, Any] = {"status": new_status}
    if is_duress is not None:
        updates["is_duress"] = is_duress

    try:
        client.table("incidents").update(updates).eq("id", incident_id).execute()
        logger.info("Updated incident %s -> status=%s is_duress=%s", incident_id, new_status, is_duress)
    except Exception as exc:
        logger.error("Supabase update failed for %s: %s", incident_id, exc, exc_info=True)
        raise


def _extract_storage_path(raw_value: Optional[str]) -> str:
    """
    Normalize either a clean object path ('INC_42_chunk_1.m4a') or a legacy public
    Supabase Storage URL ('https://.../sos-audio/INC_42_chunk_1.m4a?') into a
    relative bucket object path without ever returning a public URL.
    """
    cleaned = (raw_value or "").strip().split("?", 1)[0]
    marker = f"/{STORAGE_BUCKET}/"
    if marker in cleaned:
        cleaned = cleaned.split(marker, 1)[1]
    return cleaned.lstrip("/")


def _normalize_audio_item(clip: Dict[str, Any]) -> Dict[str, Any]:
    return {
        "chunk_index": clip["chunk_index"],
        "storage_path": _extract_storage_path(
            clip.get("storage_path") or clip.get("audio_url")
        ),
        "sha256_hash": clip["sha256_hash"],
        "hash_verified": clip["hash_verified"],
        "recorded_at": clip["recorded_at"],
    }


def save_audio_evidence(
    incident_id: str,
    chunk_index: int,
    audio_bytes: bytes,
    sha256_hash: str,
    hash_verified: bool,
    recorded_at: str,
) -> str:
    """
    Upload a .m4a audio chunk to the private Supabase Storage ('sos-audio') bucket
    with content-type 'audio/mp4' and store its object path + SHA-256 hash.
    """
    file_path = f"{incident_id}_chunk_{chunk_index}.m4a"
    client = get_supabase_client()

    if client is None:
        if not _is_test_mock_mode():
            raise RuntimeError("Supabase client is not configured.")
        local_incidents_db[incident_id]["audio_evidence"].append(
            {
                "chunk_index": chunk_index,
                "storage_path": file_path,
                "sha256_hash": sha256_hash,
                "hash_verified": hash_verified,
                "recorded_at": recorded_at,
            }
        )
        return file_path

    # Upload binary .m4a audio bytes to private Supabase Storage
    client.storage.from_(STORAGE_BUCKET).upload(
        path=file_path,
        file=audio_bytes,
        file_options={"content-type": "audio/mp4", "upsert": "true"},
    )

    # Record tamper-proof chain-of-custody entry in PostgreSQL (object path only, never public URL)
    client.table("audio_evidence").insert(
        {
            "incident_id": incident_id,
            "chunk_index": chunk_index,
            "storage_path": file_path,
            "sha256_hash": sha256_hash,
            "hash_verified": hash_verified,
            "recorded_at": recorded_at,
        }
    ).execute()

    return file_path


def list_incident_audio_signed_urls(
    incident_id: str,
    expires_in: int = SIGNED_AUDIO_URL_TTL_SECONDS,
) -> List[Dict[str, Any]]:
    """
    Return an incident's audio chunks with short-lived signed URLs (default 10 minutes).
    Handles legacy rows containing old public URLs by extracting their object path first.
    """
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return []
        inc = local_incidents_db.get(incident_id)
        if inc is None:
            return []
        clips = sorted(inc.get("audio_evidence", []), key=lambda c: c["chunk_index"])
        results: List[Dict[str, Any]] = []
        for clip in clips:
            norm = _normalize_audio_item(clip)
            storage_path = norm["storage_path"]
            signed_url = (
                f"https://mock-storage.supabase.co/storage/v1/object/sign/"
                f"{STORAGE_BUCKET}/{storage_path}?token=mock-signed&expires_in={expires_in}"
            )
            results.append(
                {
                    "chunk_index": norm["chunk_index"],
                    "storage_path": storage_path,
                    "signed_url": signed_url,
                    "expires_in": expires_in,
                    "sha256_hash": norm["sha256_hash"],
                    "hash_verified": norm["hash_verified"],
                    "recorded_at": norm["recorded_at"],
                }
            )
        return results

    audio_resp = (
        client.table("audio_evidence")
        .select("chunk_index, storage_path, sha256_hash, hash_verified, recorded_at")
        .eq("incident_id", incident_id)
        .order("chunk_index", desc=False)
        .execute()
    )
    rows = audio_resp.data or []
    if not rows:
        return []

    paths = [_extract_storage_path(row.get("storage_path")) for row in rows]
    signed_entries = client.storage.from_(STORAGE_BUCKET).create_signed_urls(
        paths, expires_in
    )

    results = []
    for idx, row in enumerate(rows):
        storage_path = paths[idx]
        signed_entry = signed_entries[idx] if idx < len(signed_entries) else {}
        signed_url = signed_entry.get("signedURL") or signed_entry.get("signedUrl")
        if not signed_url:
            raise RuntimeError(
                f"Failed to generate signed URL for {incident_id} chunk {row['chunk_index']}"
            )
        results.append(
            {
                "chunk_index": row["chunk_index"],
                "storage_path": storage_path,
                "signed_url": signed_url,
                "expires_in": expires_in,
                "sha256_hash": row["sha256_hash"],
                "hash_verified": row["hash_verified"],
                "recorded_at": row["recorded_at"],
            }
        )
    return results


def list_active_incidents(
    campus_id: Optional[str] = None,
    sanctuary_lookup: Optional[Dict[str, Dict[str, Any]]] = None,
) -> List[Dict[str, Any]]:
    """
    Return ACTIVE and DURESS_ACTIVE incidents (filtered by campus_id when given)
    with matched sanctuary details and nested audio_evidence metadata.
    """
    client = get_supabase_client()
    if client is None:
        if not _is_test_mock_mode():
            return []
        with _local_lifecycle_lock:
            items: List[Dict[str, Any]] = []
            for inc in local_incidents_db.values():
                if (
                    inc["status"] not in ("ACTIVE", "DURESS_ACTIVE")
                    or inc.get("lifecycle_state", "triggered") == "resolved"
                ):
                    continue
                if campus_id is not None and inc.get("campus_id") != campus_id:
                    continue
                copy_inc = dict(inc)
                copy_inc.setdefault("lifecycle_state", "triggered")
                copy_inc["audio_evidence"] = [
                    _normalize_audio_item(clip)
                    for clip in inc.get("audio_evidence", [])
                ]
                items.append(copy_inc)
            return items

    inc_query = (
        client.table("incidents")
        .select("*")
        .in_("status", ["ACTIVE", "DURESS_ACTIVE"])
        .neq("lifecycle_state", "resolved")
    )
    if campus_id is not None:
        inc_query = inc_query.eq("campus_id", campus_id)
    inc_resp = inc_query.order("created_at", desc=True).execute()
    rows = inc_resp.data or []
    if not rows:
        return []

    sanc_map = (
        sanctuary_lookup
        if sanctuary_lookup is not None
        else get_sanctuaries_map(campus_id=campus_id, active_only=False)
    )
    inc_ids = [row["id"] for row in rows]

    # Fetch audio evidence metadata for active incidents
    audio_resp = (
        client.table("audio_evidence")
        .select("incident_id, chunk_index, storage_path, sha256_hash, hash_verified, recorded_at")
        .in_("incident_id", inc_ids)
        .order("chunk_index", desc=False)
        .execute()
    )
    audio_by_incident: Dict[str, List[Dict[str, Any]]] = {}
    for clip in audio_resp.data or []:
        audio_by_incident.setdefault(clip["incident_id"], []).append(
            _normalize_audio_item(clip)
        )

    # Fetch user names for active incidents
    user_ids = list({row["user_id"] for row in rows})
    users_resp = (
        client.table("users")
        .select("campus_reg_id, full_name")
        .in_("campus_reg_id", user_ids)
        .execute()
    )
    user_names = {u["campus_reg_id"]: u["full_name"] for u in (users_resp.data or [])}

    result: List[Dict[str, Any]] = []
    for row in rows:
        lat = row.get("latitude")
        lon = row.get("longitude")
        nearest_haven = _build_nearest_haven_summary(row, sanc_map)

        loc_status = row.get("location_status") or (
            "unavailable" if (lat is None or lon is None) else "live"
        )
        result.append(
            {
                "incident_id": row["id"],
                "user_id": row["user_id"],
                "user_name": user_names.get(row["user_id"], "Campus Student"),
                "campus_id": row.get("campus_id"),
                "latitude": lat,
                "longitude": lon,
                "location_status": loc_status,
                "location_source": row.get("location_source"),
                "location_age_seconds": row.get("location_age_seconds"),
                "location_accuracy_m": row.get("location_accuracy_m"),
                "battery_level": row.get("battery_level"),
                "status": row["status"],
                "lifecycle_state": row.get("lifecycle_state") or "triggered",
                "acknowledged_by": row.get("acknowledged_by"),
                "acknowledged_at": row.get("acknowledged_at"),
                "responding_by": row.get("responding_by"),
                "responding_at": row.get("responding_at"),
                "resolved_by": row.get("resolved_by"),
                "resolved_at": row.get("resolved_at"),
                "resolved_outcome": row.get("resolved_outcome"),
                "resolved_note": row.get("resolved_note"),
                "is_duress": row.get("is_duress", False),
                "visual_otp_color": row["visual_otp_color"],
                "visual_otp_code": row["visual_otp_code"],
                "nearest_haven": nearest_haven,
                "created_at": row["created_at"],
                "audio_evidence": audio_by_incident.get(row["id"], []),
            }
        )

    return result


def check_supabase_ready() -> str:
    """
    Lightweight readiness check for Supabase DB connectivity.
    Returns coarse state ('mock', 'ok', or 'unavailable') without secrets or tracebacks.
    """
    if _is_test_mock_mode():
        return "mock"
    client = get_supabase_client()
    if client is None:
        return "unavailable"
    try:
        client.table("campuses").select("id").limit(1).execute()
        return "ok"
    except Exception as exc:
        logger.warning("Readiness DB check failed (%s).", type(exc).__name__)
        return "unavailable"
