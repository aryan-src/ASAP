import logging
import os
from pathlib import Path
from typing import Any, Dict, List, Optional

import firebase_admin
from firebase_admin import credentials, messaging

from backend.env_loader import BACKEND_DIR, load_backend_env

load_backend_env()

logger = logging.getLogger(__name__)

_fcm_init_attempted = False
_fcm_app: Optional[firebase_admin.App] = None


def _is_test_mock_mode() -> bool:
    return os.getenv("ASAP_USE_LOCAL_MOCK", "").strip().lower() in ("1", "true", "yes")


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

    raw_path = os.getenv("FIREBASE_CREDENTIALS_PATH", "").strip()
    if not raw_path:
        logger.warning("FIREBASE_CREDENTIALS_PATH not set; FCM push disabled.")
        return None

    resolved = _resolve_credentials_path(raw_path)
    if resolved is None:
        logger.warning("Firebase credentials file not found at %s; FCM push disabled.", raw_path)
        return None

    try:
        if firebase_admin._apps:
            _fcm_app = firebase_admin.get_app()
        else:
            cred = credentials.Certificate(str(resolved))
            _fcm_app = firebase_admin.initialize_app(cred)
        return _fcm_app
    except Exception as exc:
        logger.error("Failed to initialize Firebase Admin SDK: %s", exc, exc_info=True)
        return None


def is_fcm_ready() -> bool:
    return get_fcm_app() is not None


def send_emergency_push(tokens: List[str], incident_data: Dict[str, Any]) -> int:
    """
    Send a high-priority data-only FCM message to responder devices so locked
    Android phones wake up immediately via AsapFirebaseMessagingService.
    """
    unique_tokens = list(dict.fromkeys(t.strip() for t in tokens if t and t.strip()))
    if not unique_tokens:
        return 0

    app = get_fcm_app()
    if app is None:
        return 0

    nearest = incident_data.get("nearest_haven") or {}
    data_payload = {
        "type": "ASAP_SOS",
        "incident_id": str(incident_data.get("incident_id", "")),
        "student_id": str(incident_data.get("user_id", "")),
        "visual_otp_code": str(incident_data.get("visual_otp_code", "")),
        "visual_otp_color": str(incident_data.get("visual_otp_color", "#FFBF00")),
        "nearest_haven_name": str(nearest.get("name", "Campus Security Dispatch")),
        "distance_m": str(nearest.get("distance_m", "0")),
        "latitude": str(incident_data.get("latitude", "")),
        "longitude": str(incident_data.get("longitude", "")),
        "is_duress": "true" if incident_data.get("is_duress") else "false",
    }

    fids = [t for t in unique_tokens if ":" not in t]
    legacy_tokens = [t for t in unique_tokens if ":" in t]
    total_sent = 0

    try:
        if fids:
            fid_msg = messaging.MulticastMessage(
                fids=fids,
                data=data_payload,
                android=messaging.AndroidConfig(priority="high"),
            )
            batch_response = messaging.send_each_for_multicast(fid_msg, app=app)
            total_sent += batch_response.success_count

        if legacy_tokens:
            token_msg = messaging.MulticastMessage(
                tokens=legacy_tokens,
                data=data_payload,
                android=messaging.AndroidConfig(priority="high"),
            )
            batch_response = messaging.send_each_for_multicast(token_msg, app=app)
            total_sent += batch_response.success_count

        logger.info(
            "Dispatched FCM emergency push for %s: %d/%d succeeded.",
            data_payload["incident_id"],
            total_sent,
            len(unique_tokens),
        )
        return total_sent
    except Exception as exc:
        logger.error("FCM push dispatch failed: %s", exc, exc_info=True)
        return total_sent
