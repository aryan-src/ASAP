import base64
import json
import logging
import os
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence

import firebase_admin
from firebase_admin import credentials, messaging

from backend.env_loader import BACKEND_DIR, load_backend_env

load_backend_env()

logger = logging.getLogger(__name__)

_fcm_init_attempted = False
_fcm_app: Optional[firebase_admin.App] = None


def _is_test_mock_mode() -> bool:
    return os.getenv("ASAP_USE_LOCAL_MOCK", "").strip().lower() in ("1", "true", "yes")


def reset_fcm_state() -> None:
    """Reset cached initialization flags (primarily for isolated unit tests)."""
    global _fcm_init_attempted, _fcm_app
    _fcm_init_attempted = False
    _fcm_app = None


def _resolve_credentials_path(raw_path: str) -> Optional[Path]:
    candidate = Path(raw_path)
    if candidate.is_absolute():
        return candidate if candidate.exists() else None

    rel_backend = (BACKEND_DIR / candidate).resolve()
    if rel_backend.exists():
        return rel_backend

    rel_root = (BACKEND_DIR.parent / candidate).resolve()
    if rel_root.exists():
        return rel_root

    return None


def _parse_credentials_json(raw_value: str) -> Optional[Dict[str, Any]]:
    """
    Parse FIREBASE_CREDENTIALS_JSON from either raw JSON or base64-encoded JSON
    without ever logging secret key material.
    """
    trimmed = raw_value.strip().strip("'").strip('"')
    if not trimmed:
        return None

    json_text = trimmed
    if not trimmed.startswith("{"):
        try:
            decoded_bytes = base64.b64decode(trimmed, validate=True)
            json_text = decoded_bytes.decode("utf-8").strip()
        except Exception:
            logger.error("FIREBASE_CREDENTIALS_JSON is neither valid JSON nor valid base64.")
            return None

    try:
        parsed = json.loads(json_text)
    except Exception:
        logger.error("FIREBASE_CREDENTIALS_JSON could not be parsed as valid JSON.")
        return None

    required_fields = {"type", "project_id", "private_key", "client_email"}
    if not isinstance(parsed, dict) or not required_fields.issubset(parsed.keys()):
        logger.error("FIREBASE_CREDENTIALS_JSON is missing required Firebase service-account fields.")
        return None

    return parsed


def _load_firebase_certificate() -> Optional[credentials.Certificate]:
    """Load Firebase Admin Certificate from env JSON/base64 first, then file path."""
    raw_json = os.getenv("FIREBASE_CREDENTIALS_JSON", "").strip()
    if raw_json:
        cert_dict = _parse_credentials_json(raw_json)
        if cert_dict is not None:
            logger.info(
                "Initializing Firebase Admin SDK from FIREBASE_CREDENTIALS_JSON (project=%s).",
                cert_dict.get("project_id", "unknown"),
            )
            return credentials.Certificate(cert_dict)
        return None

    raw_path = os.getenv("FIREBASE_CREDENTIALS_PATH", "").strip()
    if not raw_path:
        logger.warning(
            "Neither FIREBASE_CREDENTIALS_JSON nor FIREBASE_CREDENTIALS_PATH is set; FCM push disabled."
        )
        return None

    resolved = _resolve_credentials_path(raw_path)
    if resolved is None:
        logger.warning("Firebase credentials file not found at %s; FCM push disabled.", raw_path)
        return None

    return credentials.Certificate(str(resolved))


def get_fcm_app() -> Optional[firebase_admin.App]:
    """Initialize Firebase Admin SDK safely with a graceful fallback if unconfigured."""
    global _fcm_init_attempted, _fcm_app
    if _is_test_mock_mode():
        return None

    if _fcm_app is not None:
        return _fcm_app

    if _fcm_init_attempted:
        return None
    _fcm_init_attempted = True

    cred = _load_firebase_certificate()
    if cred is None:
        return None

    try:
        if firebase_admin._apps:
            _fcm_app = firebase_admin.get_app()
        else:
            _fcm_app = firebase_admin.initialize_app(cred)
        return _fcm_app
    except Exception as exc:
        logger.error("Failed to initialize Firebase Admin SDK: %s", exc, exc_info=True)
        return None


def is_fcm_ready() -> bool:
    return get_fcm_app() is not None


def _log_batch_failures(incident_id: str, batch_response: Any) -> int:
    failures = getattr(batch_response, "failure_count", 0) or 0
    if failures == 0:
        return 0

    for idx, send_resp in enumerate(getattr(batch_response, "responses", []) or []):
        if not getattr(send_resp, "success", True):
            err = getattr(send_resp, "exception", None)
            err_msg = str(err) if err is not None else "Unknown FCM error"
            logger.warning(
                "FCM token #%d delivery error for %s: %s",
                idx + 1,
                incident_id,
                err_msg,
            )
            print(f"[ASAP FCM] Delivery error for {incident_id} (recipient #{idx + 1}): {err_msg}")
    return failures


def build_fcm_location_summary(incident_data: Dict[str, Any]) -> str:
    """Format explicit location freshness/availability text for guard FCM pushes."""
    loc_status = str(incident_data.get("location_status") or "").strip().lower()
    lat = incident_data.get("latitude")
    lon = incident_data.get("longitude")
    if loc_status == "unavailable" or lat is None or lon is None:
        return "location unavailable"

    if loc_status == "stale":
        age = incident_data.get("location_age_seconds")
        if age is None:
            return "stale location"
        age_int = max(0, int(age))
        if age_int >= 60:
            return f"stale location ({max(1, round(age_int / 60))}m old)"
        return f"stale location ({age_int}s old)"

    return "live"


def _send_multicast_data(
    tokens: List[str],
    data_payload: Dict[str, str],
    *,
    incident_id: str,
    label: str,
) -> int:
    """Shared high-priority data-only FCM multicast helper (fids + legacy tokens)."""
    unique_tokens = list(dict.fromkeys(t.strip() for t in tokens if t and t.strip()))
    if not unique_tokens:
        logger.info("%s skipped for %s: zero responder tokens provided.", label, incident_id)
        return 0

    app = get_fcm_app()
    if app is None:
        logger.warning(
            "%s skipped for %s (%d token(s)): Firebase Admin SDK not initialized.",
            label,
            incident_id,
            len(unique_tokens),
        )
        print(
            f"[ASAP FCM] Skipped {label} for {incident_id} ({len(unique_tokens)} token(s)): "
            "Firebase Admin SDK not initialized."
        )
        return 0

    fids = [t for t in unique_tokens if ":" not in t]
    legacy_tokens = [t for t in unique_tokens if ":" in t]
    total_sent = 0
    total_failed = 0

    try:
        if fids:
            fid_msg = messaging.MulticastMessage(
                fids=fids,
                data=data_payload,
                android=messaging.AndroidConfig(priority="high"),
            )
            batch_response = messaging.send_each_for_multicast(fid_msg, app=app)
            total_sent += batch_response.success_count
            total_failed += _log_batch_failures(incident_id, batch_response)

        if legacy_tokens:
            token_msg = messaging.MulticastMessage(
                tokens=legacy_tokens,
                data=data_payload,
                android=messaging.AndroidConfig(priority="high"),
            )
            batch_response = messaging.send_each_for_multicast(token_msg, app=app)
            total_sent += batch_response.success_count
            total_failed += _log_batch_failures(incident_id, batch_response)

        logger.info(
            "Dispatched %s for %s: %d/%d succeeded (%d failed).",
            label,
            incident_id,
            total_sent,
            len(unique_tokens),
            total_failed,
        )
        print(
            f"[ASAP FCM] Dispatched {label} for {incident_id}: "
            f"{total_sent}/{len(unique_tokens)} succeeded ({total_failed} failed)."
        )
        return total_sent
    except Exception as exc:
        logger.error("%s dispatch failed for %s: %s", label, incident_id, exc, exc_info=True)
        print(f"[ASAP FCM] {label} dispatch exception for {incident_id}: {exc}")
        return total_sent


def send_emergency_push(tokens: List[str], incident_data: Dict[str, Any]) -> int:
    """
    Send a high-priority data-only ASAP_SOS push to campus responders.
    Never includes raw coordinates.
    """
    incident_id = str(incident_data.get("incident_id", "UNKNOWN"))
    nearest = incident_data.get("nearest_haven") or {}
    loc_status = str(incident_data.get("location_status") or "").strip().lower()
    lat = incident_data.get("latitude")
    lon = incident_data.get("longitude")
    if not loc_status:
        loc_status = "unavailable" if (lat is None or lon is None) else "live"

    location_summary = build_fcm_location_summary(incident_data)
    base_haven_name = str(nearest.get("name") or "Campus Security Dispatch")
    if loc_status == "unavailable":
        display_haven = f"Campus Security Dispatch ({location_summary})"
    elif loc_status == "stale":
        display_haven = f"{base_haven_name} ({location_summary})"
    else:
        display_haven = base_haven_name

    raw_age = incident_data.get("location_age_seconds")
    data_payload = {
        "type": "ASAP_SOS",
        "incident_id": incident_id,
        "student_id": str(incident_data.get("user_id", "")),
        "visual_otp_code": str(incident_data.get("visual_otp_code", "")),
        "visual_otp_color": str(incident_data.get("visual_otp_color", "#FFBF00")),
        "nearest_haven_name": display_haven,
        "distance_m": str(nearest.get("distance_m", "0")) if loc_status != "unavailable" else "0",
        "location_status": loc_status,
        "location_age_seconds": "" if raw_age is None else str(raw_age),
        "location_summary": location_summary,
        "is_duress": "true" if incident_data.get("is_duress") else "false",
    }
    return _send_multicast_data(
        tokens,
        data_payload,
        incident_id=incident_id,
        label="ASAP_SOS",
    )


def send_incident_update_push(
    tokens: List[str],
    *,
    incident_id: str,
    student_id: str,
    lifecycle_state: str,
    acknowledged_by: Optional[str] = None,
    actor_id: Optional[str] = None,
    resolved_outcome: Optional[str] = None,
    timestamp: Optional[str] = None,
    resolve_request_status: Optional[str] = None,
    resolve_requested_by: Optional[str] = None,
    resolve_request_expires_at: Optional[str] = None,
    needs_admin_review: Optional[bool] = None,
    needs_admin_review_reason: Optional[str] = None,
) -> int:
    """
    Send high-priority data-only ASAP_INCIDENT_UPDATE push so other guards'
    alarms stop immediately on acknowledge/resolve and responder UIs update.
    Never includes raw coordinates.
    """
    data_payload = {
        "type": "ASAP_INCIDENT_UPDATE",
        "incident_id": incident_id,
        "student_id": str(student_id or ""),
        "lifecycle_state": str(lifecycle_state),
        "acknowledged_by": str(acknowledged_by or ""),
        "actor_id": str(actor_id or ""),
        "resolved_outcome": str(resolved_outcome or ""),
        "timestamp": str(timestamp or ""),
        "resolve_request_status": str(resolve_request_status or ""),
        "resolve_requested_by": str(resolve_requested_by or ""),
        "resolve_request_expires_at": str(resolve_request_expires_at or ""),
        "needs_admin_review": (
            "true" if needs_admin_review is True else ("false" if needs_admin_review is False else "")
        ),
        "needs_admin_review_reason": str(needs_admin_review_reason or ""),
    }
    return _send_multicast_data(
        tokens,
        data_payload,
        incident_id=incident_id,
        label=f"ASAP_INCIDENT_UPDATE({lifecycle_state})",
    )


def send_needs_admin_review_push(
    tokens: List[str],
    *,
    incident_id: str,
    student_id: str,
    reason: str,
    resolve_request_status: str,
    excluded_guard_id: Optional[str] = None,
    nearest_haven_name: Optional[str] = None,
    location_status: str = "unavailable",
    location_age_seconds: Optional[int] = None,
    location_summary: str = "Location unavailable",
    visual_otp_color: str = "#FFBF00",
    visual_otp_code: str = "",
    timestamp: Optional[str] = None,
) -> int:
    """
    Alert other campus guards (never the requester) that a resolve request was
    rejected by the student or timed out and now requires admin review.
    Never includes raw coordinates.
    """
    data_payload = {
        "type": "ASAP_NEEDS_ADMIN_REVIEW",
        "incident_id": incident_id,
        "student_id": str(student_id or ""),
        "reason": str(reason or ""),
        "resolve_request_status": str(resolve_request_status or ""),
        "needs_admin_review": "true",
        "excluded_guard_id": str(excluded_guard_id or ""),
        "nearest_haven_name": str(nearest_haven_name or "Campus Security Dispatch"),
        "location_status": str(location_status or "unavailable"),
        "location_age_seconds": "" if location_age_seconds is None else str(location_age_seconds),
        "location_summary": str(location_summary or "Location unavailable"),
        "visual_otp_color": str(visual_otp_color or "#FFBF00"),
        "visual_otp_code": str(visual_otp_code or ""),
        "timestamp": str(timestamp or ""),
    }
    return _send_multicast_data(
        tokens,
        data_payload,
        incident_id=incident_id,
        label=f"ASAP_NEEDS_ADMIN_REVIEW({reason})",
    )


def send_duress_escalated_push(
    tokens: List[str],
    *,
    incident_id: str,
    student_id: str,
    lifecycle_state: str,
    excluded_guard_id: Optional[str] = None,
    excluded_guard_ids: Optional[Sequence[str]] = None,
    needs_admin_review: bool = False,
    needs_admin_review_reason: Optional[str] = None,
    nearest_haven_name: Optional[str] = None,
    location_status: str = "unavailable",
    location_age_seconds: Optional[int] = None,
    location_summary: str = "Location unavailable",
    visual_otp_color: str = "#FFBF00",
    visual_otp_code: str = "",
    timestamp: Optional[str] = None,
) -> int:
    """
    Alert other campus guards (never masked/involved guards) that a student
    entered their Duress PIN (confirm or late offline duress). Never includes raw coords.
    """
    excluded_list = [
        uid.strip()
        for uid in (excluded_guard_ids or ())
        if uid and uid.strip()
    ]
    if excluded_guard_id and excluded_guard_id.strip() and excluded_guard_id.strip() not in excluded_list:
        excluded_list.insert(0, excluded_guard_id.strip())
    data_payload = {
        "type": "ASAP_DURESS_ALERT",
        "incident_id": incident_id,
        "student_id": str(student_id or ""),
        "status": "DURESS_ACTIVE",
        "lifecycle_state": str(lifecycle_state or "responding"),
        "is_duress": "true",
        "excluded_guard_id": excluded_list[0] if excluded_list else "",
        "excluded_guard_ids": ",".join(excluded_list),
        "needs_admin_review": "true" if needs_admin_review else "false",
        "needs_admin_review_reason": str(needs_admin_review_reason or ""),
        "reason": str(needs_admin_review_reason or ""),
        "nearest_haven_name": str(nearest_haven_name or "Campus Security Dispatch"),
        "location_status": str(location_status or "unavailable"),
        "location_age_seconds": "" if location_age_seconds is None else str(location_age_seconds),
        "location_summary": str(location_summary or "Location unavailable"),
        "visual_otp_color": str(visual_otp_color or "#FFBF00"),
        "visual_otp_code": str(visual_otp_code or ""),
        "timestamp": str(timestamp or ""),
    }
    return _send_multicast_data(
        tokens,
        data_payload,
        incident_id=incident_id,
        label="ASAP_DURESS_ALERT",
    )


def send_sos_cancelled_push(
    tokens: List[str],
    *,
    incident_id: str,
    student_id: str,
    timestamp: Optional[str] = None,
) -> int:
    """
    Send high-priority data-only ASAP_SOS_CANCELLED push when a student enters
    their real deactivation PIN. Never called on duress PIN. No raw coords.
    """
    data_payload = {
        "type": "ASAP_SOS_CANCELLED",
        "incident_id": incident_id,
        "student_id": str(student_id or ""),
        "lifecycle_state": "resolved",
        "resolved_outcome": "student_cancelled",
        "timestamp": str(timestamp or ""),
    }
    return _send_multicast_data(
        tokens,
        data_payload,
        incident_id=incident_id,
        label="ASAP_SOS_CANCELLED",
    )


def send_student_resolve_request_push(
    tokens: List[str],
    *,
    incident_id: str,
    student_id: str,
    requested_by: Optional[str] = None,
    requested_at: Optional[str] = None,
    expires_at: Optional[str] = None,
    outcome: Optional[str] = None,
    note: Optional[str] = None,
    timestamp: Optional[str] = None,
) -> int:
    """
    Send high-priority data-only ASAP_RESOLVE_REQUEST push to a non-duress student's
    device so locked or backgrounded phones wake with a confirmation notification.
    """
    data_payload = {
        "type": "ASAP_RESOLVE_REQUEST",
        "incident_id": incident_id,
        "student_id": str(student_id or ""),
        "requested_by": str(requested_by or ""),
        "requested_at": str(requested_at or ""),
        "expires_at": str(expires_at or ""),
        "outcome": str(outcome or ""),
        "note": str(note or ""),
        "timestamp": str(timestamp or requested_at or ""),
    }
    return _send_multicast_data(
        tokens,
        data_payload,
        incident_id=incident_id,
        label="ASAP_RESOLVE_REQUEST",
    )


def send_student_status_push(
    tokens: List[str],
    *,
    incident_id: str,
    student_id: str,
    lifecycle_state: str,
    status_message: str,
    timestamp: Optional[str] = None,
) -> int:
    """
    Send high-priority data-only ASAP_STUDENT_STATUS push to a non-duress student
    device so status labels stay synced in foreground, background, and restart.
    """
    data_payload = {
        "type": "ASAP_STUDENT_STATUS",
        "incident_id": incident_id,
        "student_id": str(student_id or ""),
        "lifecycle_state": str(lifecycle_state or ""),
        "status_message": str(status_message or ""),
        "timestamp": str(timestamp or ""),
    }
    return _send_multicast_data(
        tokens,
        data_payload,
        incident_id=incident_id,
        label=f"ASAP_STUDENT_STATUS({lifecycle_state})",
    )


def send_student_sos_closed_push(
    tokens: List[str],
    *,
    incident_id: str,
    student_id: str,
    closed_reason: Optional[str] = None,
    is_duress: bool = False,
    timestamp: Optional[str] = None,
) -> int:
    """
    Send high-priority data-only ASAP_SOS_CLOSED push to the student's device so
    active or covert SOS sessions stop after an explicit close. Duress closes
    remain completely silent on the student phone.
    """
    data_payload = {
        "type": "ASAP_SOS_CLOSED",
        "incident_id": incident_id,
        "student_id": str(student_id or ""),
        "closed_reason": str(closed_reason or ""),
        "is_duress": "true" if is_duress else "false",
        "lifecycle_state": "resolved",
        "status_message": "" if is_duress else "Resolved",
        "timestamp": str(timestamp or ""),
    }
    return _send_multicast_data(
        tokens,
        data_payload,
        incident_id=incident_id,
        label="ASAP_SOS_CLOSED",
    )
