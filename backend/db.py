import logging
import os
from typing import Any, Dict, List, Optional

from supabase import Client, create_client

from backend.env_loader import load_backend_env
from backend.geo_math import STANDARD_SANCTUARIES, haversine_meters

# Load secrets from backend/.env (regardless of current working directory)
load_backend_env()

logger = logging.getLogger(__name__)

STORAGE_BUCKET = "sos-audio"
SIGNED_AUDIO_URL_TTL_SECONDS = 600  # 10 minutes

# Isolated in-memory fallback store (used in pytest and when cloud keys are absent)
local_incidents_db: Dict[str, Dict[str, Any]] = {}
local_fcm_tokens: Dict[str, Dict[str, str]] = {}
local_users_db: Dict[str, Dict[str, Any]] = {}

_supabase_client: Optional[Client] = None


def _is_test_mock_mode() -> bool:
    return os.getenv("ASAP_USE_LOCAL_MOCK", "").strip().lower() in ("1", "true", "yes")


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


def get_sanctuaries_map() -> Dict[str, Dict[str, Any]]:
    """Fetch active sanctuaries from Supabase, falling back to STANDARD_SANCTUARIES."""
    client = get_supabase_client()
    if client is None:
        return {s["id"]: s for s in STANDARD_SANCTUARIES}

    try:
        resp = client.table("sanctuaries").select("*").eq("is_active", True).execute()
        rows = resp.data or []
        if rows:
            return {row["id"]: row for row in rows}
    except Exception as exc:
        logger.error("Failed to load sanctuaries from Supabase: %s", exc, exc_info=True)

    return {s["id"]: s for s in STANDARD_SANCTUARIES}


def get_user_by_reg_id(campus_reg_id: str) -> Optional[Dict[str, Any]]:
    """Look up user profile, role, and credential hashes by campus_reg_id."""
    client = get_supabase_client()
    if client is not None:
        try:
            resp = (
                client.table("users")
                .select("campus_reg_id, full_name, role, password_hash, real_pin_hash, duress_pin_hash")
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

    user = local_users_db.get(campus_reg_id)
    return dict(user) if user is not None else None


def upsert_user(
    campus_reg_id: str,
    full_name: str,
    role: str,
    password_hash: str,
    real_pin_hash: Optional[str] = None,
    duress_pin_hash: Optional[str] = None,
) -> Dict[str, Any]:
    """Create or update a user with hashed credentials (never plaintext PINs)."""
    client = get_supabase_client()
    if client is None:
        existing = local_users_db.get(campus_reg_id, {})
        record = {
            "campus_reg_id": campus_reg_id,
            "full_name": full_name,
            "role": role,
            "password_hash": password_hash,
            "real_pin_hash": real_pin_hash,
            "duress_pin_hash": duress_pin_hash,
            "fcm_token": existing.get("fcm_token"),
        }
        local_users_db[campus_reg_id] = record
        return dict(record)

    payload: Dict[str, Any] = {
        "campus_reg_id": campus_reg_id,
        "full_name": full_name,
        "role": role,
        "password_hash": password_hash,
        "real_pin_hash": real_pin_hash,
        "duress_pin_hash": duress_pin_hash,
    }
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


def upsert_user_fcm_token(
    campus_reg_id: str,
    fcm_token: str,
) -> Optional[Dict[str, Any]]:
    """
    Update an existing user's FCM push token in Supabase users (or local mock).
    Returns None if the user does not exist; never creates passwordless users or changes role.
    """
    client = get_supabase_client()
    if client is None:
        user = local_users_db.get(campus_reg_id)
        if user is None:
            return None
        user["fcm_token"] = fcm_token
        record = {
            "campus_reg_id": campus_reg_id,
            "full_name": user.get("full_name", ""),
            "role": user["role"],
            "fcm_token": fcm_token,
        }
        local_fcm_tokens[campus_reg_id] = record
        return record

    try:
        existing = (
            client.table("users")
            .select("campus_reg_id, full_name, role")
            .eq("campus_reg_id", campus_reg_id)
            .limit(1)
            .execute()
        )
        if not existing.data:
            return None

        user_row = existing.data[0]
        client.table("users").update({"fcm_token": fcm_token}).eq(
            "campus_reg_id", campus_reg_id
        ).execute()
        logger.info("Registered FCM token for %s (%s)", campus_reg_id, user_row["role"])
        return {
            "campus_reg_id": campus_reg_id,
            "role": user_row["role"],
            "fcm_token": fcm_token,
        }
    except Exception as exc:
        logger.error("Failed to save FCM token for %s: %s", campus_reg_id, exc, exc_info=True)
        raise


def get_responder_fcm_tokens() -> List[str]:
    """Fetch all active guard & safe-haven FCM tokens for emergency wake alerts."""
    client = get_supabase_client()
    if client is None:
        return [
            entry["fcm_token"]
            for entry in local_fcm_tokens.values()
            if entry.get("role") in ("guard", "sanctuary_hub") and entry.get("fcm_token")
        ]

    tokens: List[str] = []
    try:
        users_resp = (
            client.table("users")
            .select("fcm_token")
            .in_("role", ["guard", "sanctuary_hub"])
            .not_.is_("fcm_token", "null")
            .execute()
        )
        for row in users_resp.data or []:
            if row.get("fcm_token"):
                tokens.append(row["fcm_token"])

        sanc_resp = (
            client.table("sanctuaries")
            .select("fcm_token")
            .eq("is_active", True)
            .not_.is_("fcm_token", "null")
            .execute()
        )
        for row in sanc_resp.data or []:
            if row.get("fcm_token"):
                tokens.append(row["fcm_token"])
    except Exception as exc:
        logger.error("Failed to fetch responder FCM tokens: %s", exc, exc_info=True)

    return list(dict.fromkeys(tokens))


def create_incident(incident_record: Dict[str, Any]) -> None:
    """Persist a newly triggered SOS incident to Supabase PostgreSQL or local memory."""
    client = get_supabase_client()
    if client is None:
        logger.warning(
            "Supabase client inactive; saving incident %s to local memory only.",
            incident_record["incident_id"],
        )
        local_incidents_db[incident_record["incident_id"]] = incident_record
        return

    nearest = incident_record.get("nearest_haven")
    row = {
        "id": incident_record["incident_id"],
        "user_id": incident_record["user_id"],
        "latitude": incident_record["latitude"],
        "longitude": incident_record["longitude"],
        "battery_level": incident_record.get("battery_level"),
        "is_duress": incident_record.get("is_duress", False),
        "status": incident_record["status"],
        "visual_otp_color": incident_record["visual_otp_color"],
        "visual_otp_code": incident_record["visual_otp_code"],
        "nearest_sanctuary_id": nearest["id"] if nearest else None,
        "created_at": incident_record["created_at"],
    }
    try:
        client.table("incidents").insert(row).execute()
        logger.info("Persisted incident %s to Supabase PostgreSQL.", row["id"])
    except Exception as exc:
        logger.error("Supabase incident insert failed for %s: %s", row["id"], exc, exc_info=True)
        raise


def get_incident(incident_id: str) -> Optional[Dict[str, Any]]:
    """Check if an incident exists and return its minimal record."""
    client = get_supabase_client()
    if client is None:
        return local_incidents_db.get(incident_id)

    resp = client.table("incidents").select("*").eq("id", incident_id).limit(1).execute()
    return resp.data[0] if resp.data else None


def update_incident_status(
    incident_id: str,
    new_status: str,
    is_duress: Optional[bool] = None,
) -> None:
    """Update an incident's status (and optional is_duress flag) in PostgreSQL or memory."""
    client = get_supabase_client()
    if client is None:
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
    sanctuary_lookup: Optional[Dict[str, Dict[str, Any]]] = None,
) -> List[Dict[str, Any]]:
    """
    Return all ACTIVE and DURESS_ACTIVE incidents with matched sanctuary details
    and nested audio_evidence metadata (object paths only, no URLs).
    """
    client = get_supabase_client()
    if client is None:
        items: List[Dict[str, Any]] = []
        for inc in local_incidents_db.values():
            if inc["status"] in ("ACTIVE", "DURESS_ACTIVE"):
                copy_inc = dict(inc)
                copy_inc["audio_evidence"] = [
                    _normalize_audio_item(clip)
                    for clip in inc.get("audio_evidence", [])
                ]
                items.append(copy_inc)
        return items

    inc_resp = (
        client.table("incidents")
        .select("*")
        .in_("status", ["ACTIVE", "DURESS_ACTIVE"])
        .order("created_at", desc=True)
        .execute()
    )
    rows = inc_resp.data or []
    if not rows:
        return []

    sanc_map = sanctuary_lookup if sanctuary_lookup is not None else get_sanctuaries_map()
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
        sanc_id = row.get("nearest_sanctuary_id")
        nearest_haven = None
        if sanc_id and sanc_id in sanc_map:
            s = sanc_map[sanc_id]
            dist = haversine_meters(row["latitude"], row["longitude"], s["latitude"], s["longitude"])
            nearest_haven = {
                "id": s["id"],
                "name": s["name"],
                "distance_m": round(dist, 1),
                "latitude": s["latitude"],
                "longitude": s["longitude"],
            }

        result.append(
            {
                "incident_id": row["id"],
                "user_id": row["user_id"],
                "user_name": user_names.get(row["user_id"], "Campus Student"),
                "latitude": row["latitude"],
                "longitude": row["longitude"],
                "battery_level": row.get("battery_level"),
                "status": row["status"],
                "is_duress": row.get("is_duress", False),
                "visual_otp_color": row["visual_otp_color"],
                "visual_otp_code": row["visual_otp_code"],
                "nearest_haven": nearest_haven,
                "created_at": row["created_at"],
                "audio_evidence": audio_by_incident.get(row["id"], []),
            }
        )

    return result
