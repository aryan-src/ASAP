import asyncio
from contextlib import asynccontextmanager
import hashlib
import json
import logging
import math
import os
from pathlib import Path
import random
from datetime import datetime, timedelta, timezone
import threading
import time
from typing import Any, Dict, List, Optional, Sequence, Tuple
import uuid

from fastapi import (
    BackgroundTasks,
    Depends,
    FastAPI,
    File,
    Form,
    HTTPException,
    Request,
    Response,
    UploadFile,
    status,
)
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse

from backend import auth, db, fcm_service, observability, redis_geo
from backend.schemas import (
    AdminCloseIncidentRequest,
    AudioSignedChunkResponse,
    AudioUploadResponse,
    CampusConfigResponse,
    FcmTokenRegisterRequest,
    FcmTokenRegisterResponse,
    IncidentActiveResponse,
    IncidentTransitionResponse,
    LoginRequest,
    LoginResponse,
    MapTileConfigResponse,
    NearestHavenResponse,
    PinVerifyRequest,
    PinVerifyResponse,
    ResolveIncidentRequest,
    ResolveRequestRespondRequest,
    ResolveRequestRespondResponse,
    SOSCancelByClientRequest,
    SOSCancelByClientResponse,
    SOSCancelRequest,
    SOSCancelResponse,
    SOSTriggerRequest,
    SOSTriggerResponse,
    SanctuaryResponse,
    StudentMyActiveSosResponse,
    StudentResolveRequestView,
)

DASHBOARD_HTML_PATH = Path(__file__).resolve().parent.parent / "web" / "console" / "index.html"

logger = logging.getLogger(__name__)

# Initialize Sentry backend error tracking (disabled cleanly when SENTRY_DSN is empty)
observability.init_sentry()

READINESS_CACHE_TTL_SECONDS = 10.0
DEFAULT_RESOLVE_CONFIRM_TIMEOUT_SECONDS = 120
DEFAULT_SOS_ACK_TIMEOUT_SECONDS = 120
RESOLVE_SWEEP_INTERVAL_SECONDS = 5.0
_readiness_lock = threading.Lock()
_readiness_cache: Optional[Tuple[float, int, Dict[str, Any]]] = None


def get_resolve_confirm_timeout_seconds() -> int:
    raw = os.getenv("RESOLVE_CONFIRM_TIMEOUT_SECONDS", "").strip()
    if not raw:
        return DEFAULT_RESOLVE_CONFIRM_TIMEOUT_SECONDS
    try:
        parsed = int(raw)
    except ValueError:
        return DEFAULT_RESOLVE_CONFIRM_TIMEOUT_SECONDS
    return max(1, min(3600, parsed))


def get_sos_ack_timeout_seconds() -> int:
    raw = os.getenv("SOS_ACK_TIMEOUT_SECONDS", "").strip()
    if not raw:
        return DEFAULT_SOS_ACK_TIMEOUT_SECONDS
    try:
        parsed = int(raw)
    except ValueError:
        return DEFAULT_SOS_ACK_TIMEOUT_SECONDS
    return max(1, min(3600, parsed))


def _build_push_location_context(incident: Dict[str, Any]) -> Dict[str, Any]:
    loc_status = incident.get("location_status") or (
        "unavailable"
        if incident.get("latitude") is None or incident.get("longitude") is None
        else "live"
    )
    loc_age = incident.get("location_age_seconds")
    if loc_status == "unavailable":
        loc_summary = "Location unavailable"
    elif loc_status == "stale":
        loc_summary = (
            f"Cached location (~{loc_age}s old)"
            if loc_age is not None
            else "Cached location"
        )
    else:
        loc_summary = "Live GPS"

    nearest_haven_name = None
    nearest = incident.get("nearest_haven")
    if isinstance(nearest, dict) and nearest.get("name"):
        nearest_haven_name = str(nearest["name"])
    elif incident.get("nearest_sanctuary_id"):
        sanc_map = db.get_sanctuaries_map(
            campus_id=incident.get("campus_id"), active_only=False
        )
        sanc = sanc_map.get(incident["nearest_sanctuary_id"])
        if sanc and sanc.get("name"):
            nearest_haven_name = str(sanc["name"])

    return {
        "nearest_haven_name": nearest_haven_name or "Campus Security Dispatch",
        "location_status": loc_status,
        "location_age_seconds": loc_age,
        "location_summary": loc_summary,
    }


def _dispatch_needs_admin_review_alert(
    incident: Dict[str, Any],
    *,
    reason: str,
    background_tasks: Optional[BackgroundTasks] = None,
) -> None:
    requester = incident.get("resolve_requested_by")
    exclude_ids = list(
        dict.fromkeys(
            uid
            for uid in ([requester] + db._get_masked_guard_ids(incident))
            if uid
        )
    )
    campus_id = incident.get("campus_id")
    inc_id = incident.get("incident_id") or incident.get("id") or ""
    loc_ctx = _build_push_location_context(incident)

    def _send() -> None:
        try:
            tokens = db.get_responder_fcm_tokens(
                campus_id=campus_id,
                exclude_user_ids=exclude_ids,
            )
            if tokens:
                fcm_service.send_needs_admin_review_push(
                    tokens,
                    incident_id=inc_id,
                    student_id=incident.get("user_id", ""),
                    reason=reason,
                    resolve_request_status=incident.get("resolve_request_status", reason),
                    excluded_guard_id=exclude_ids[0] if exclude_ids else None,
                    nearest_haven_name=loc_ctx["nearest_haven_name"],
                    location_status=loc_ctx["location_status"],
                    location_age_seconds=loc_ctx["location_age_seconds"],
                    location_summary=loc_ctx["location_summary"],
                    visual_otp_color=incident.get("visual_otp_color", "#FFBF00"),
                    visual_otp_code=incident.get("visual_otp_code", ""),
                    timestamp=incident.get("needs_admin_review_at") or incident.get("unacked_escalated_at"),
                )
        except Exception as exc:
            logger.warning("Failed to dispatch needs-admin-review alert for %s: %s", inc_id, exc)

    if background_tasks is not None:
        background_tasks.add_task(_send)
    else:
        _send()


def _dispatch_late_duress_reopen_push(
    incident: Dict[str, Any],
    *,
    background_tasks: BackgroundTasks,
) -> None:
    exclude_ids = db._get_masked_guard_ids(incident)
    campus_id = incident.get("campus_id")
    inc_id = incident.get("incident_id") or incident.get("id") or ""
    student_id = incident.get("user_id", "")
    ts = incident.get("late_duress_reopened_at") or incident.get("needs_admin_review_at") or datetime.now(timezone.utc).isoformat()
    loc_ctx = _build_push_location_context(incident)

    def _send() -> None:
        try:
            other_tokens = db.get_responder_fcm_tokens(
                campus_id=campus_id,
                exclude_user_ids=exclude_ids,
            )
            if other_tokens:
                fcm_service.send_duress_escalated_push(
                    other_tokens,
                    incident_id=inc_id,
                    student_id=student_id,
                    lifecycle_state=incident.get("lifecycle_state", "triggered"),
                    excluded_guard_id=exclude_ids[0] if exclude_ids else None,
                    excluded_guard_ids=exclude_ids,
                    needs_admin_review=True,
                    needs_admin_review_reason="late_offline_duress",
                    nearest_haven_name=loc_ctx["nearest_haven_name"],
                    location_status=loc_ctx["location_status"],
                    location_age_seconds=loc_ctx["location_age_seconds"],
                    location_summary=loc_ctx["location_summary"],
                    visual_otp_color=incident.get("visual_otp_color", "#FFBF00"),
                    visual_otp_code=incident.get("visual_otp_code", ""),
                    timestamp=ts,
                )
        except Exception as exc:
            logger.warning("Failed to dispatch late duress alert for %s: %s", inc_id, exc)

    background_tasks.add_task(_send)


def _process_expired_resolve_requests(
    *,
    background_tasks: Optional[BackgroundTasks] = None,
    now_iso: Optional[str] = None,
) -> List[Dict[str, Any]]:
    expired_list = db.expire_overdue_resolve_requests(now_iso=now_iso)
    for inc in expired_list:
        _dispatch_needs_admin_review_alert(
            inc,
            reason="timeout",
            background_tasks=background_tasks,
        )
    return expired_list


def _process_unacknowledged_escalations(
    *,
    background_tasks: Optional[BackgroundTasks] = None,
    now_iso: Optional[str] = None,
) -> List[Dict[str, Any]]:
    escalated_list = db.escalate_unacknowledged_incidents(now_iso=now_iso)
    for inc in escalated_list:
        _dispatch_needs_admin_review_alert(
            inc,
            reason=inc.get("needs_admin_review_reason") or "unacknowledged_timeout",
            background_tasks=background_tasks,
        )
    return escalated_list


async def _resolve_timeout_sweep_loop(stop_event: asyncio.Event) -> None:
    while not stop_event.is_set():
        try:
            await asyncio.wait_for(
                stop_event.wait(),
                timeout=RESOLVE_SWEEP_INTERVAL_SECONDS,
            )
            break
        except asyncio.TimeoutError:
            try:
                _process_expired_resolve_requests()
                _process_unacknowledged_escalations()
            except Exception as exc:
                logger.warning("Background timeout sweep error: %s", exc)


def reset_readiness_cache() -> None:
    """Clear cached /health/ready response (for isolated unit tests)."""
    global _readiness_cache
    with _readiness_lock:
        _readiness_cache = None


@asynccontextmanager
async def lifespan(app: FastAPI):
    """Verify JWT config, cloud connections, and seed per-campus sanctuaries into Upstash Redis GEO on boot."""
    if auth.is_mock_user_seeding_enabled() and not auth.is_test_mock_mode():
        raise RuntimeError(
            "ASAP_MOCK_SEED_USERS=1 cannot be enabled unless ASAP_USE_LOCAL_MOCK=1."
        )

    # Refuse startup if JWT_SECRET is missing or < 32 chars (unless ASAP_USE_LOCAL_MOCK=1)
    auth.get_jwt_secret()

    supa_ready = db.get_supabase_client() is not None
    print(f"[ASAP Startup] Supabase PostgreSQL & Storage: {'CONNECTED' if supa_ready else 'IN-MEMORY FALLBACK'}")

    if auth.is_test_mock_mode():
        if not db.local_campuses_db:
            db.seed_mock_defaults()
            print("[ASAP Startup] Mock mode ON: loaded synthetic 'Test Campus (mock)' fixture.")
        if auth.is_mock_user_seeding_enabled():
            seeded_users = db.seed_mock_users(
                auth.hash_secret,
                auth.build_offline_pin_bundle,
            )
            if seeded_users:
                print("[ASAP Startup] Mock dev users seeded (in-memory only, printed ONCE):")
                for entry in seeded_users:
                    parts = [
                        f"user_id={entry['user_id']}",
                        f"role={entry['role']}",
                        f"campus={entry['campus_id']}",
                        f"password={entry['password']}",
                    ]
                    if "real_pin" in entry:
                        parts.append(f"real_pin={entry['real_pin']}")
                        parts.append(f"duress_pin={entry['duress_pin']}")
                    print("  - " + ", ".join(parts))

    try:
        campuses = db.list_campuses(active_only=True)
        if not campuses:
            logger.warning(
                "No active campuses found. Run `python -m backend.scripts.seed_campus` before serving traffic."
            )
            print(
                "[ASAP Startup] WARNING: No active campuses seeded! "
                "/api/v1/campus/config will return an error until a campus is seeded."
            )
        else:
            total_seeded = 0
            for campus in campuses:
                cid = campus["id"]
                sanctuaries_map = db.get_sanctuaries_map(campus_id=cid)
                total_seeded += redis_geo.seed_sanctuaries_redis(
                    campus_id=cid,
                    sanctuaries=list(sanctuaries_map.values()),
                )
            if total_seeded:
                print(
                    f"[ASAP Startup] Upstash Redis GEO: CONNECTED "
                    f"({total_seeded} sanctuaries across {len(campuses)} campus(es))"
                )
            else:
                print("[ASAP Startup] Upstash Redis GEO: FALLBACK (using local Haversine)")
    except Exception as exc:
        logger.warning("Startup Redis GEO seed skipped (%s).", exc)
        print(f"[ASAP Startup] Upstash Redis GEO: FALLBACK ({exc})")

    fcm_ready = fcm_service.is_fcm_ready()
    print(f"[ASAP Startup] Firebase FCM Admin: {'CONNECTED' if fcm_ready else 'FALLBACK (push disabled)'}")
    try:
        expired_on_boot = _process_expired_resolve_requests()
        if expired_on_boot:
            print(
                f"[ASAP Startup] Escalated {len(expired_on_boot)} overdue resolve request(s) to admin review."
            )
        unacked_on_boot = _process_unacknowledged_escalations()
        if unacked_on_boot:
            print(
                f"[ASAP Startup] Escalated {len(unacked_on_boot)} unacknowledged SOS incident(s) to admin review."
            )
    except Exception as exc:
        logger.warning("Startup overdue sweep skipped (%s).", exc)

    sweep_stop_event = asyncio.Event()
    sweep_task = asyncio.create_task(_resolve_timeout_sweep_loop(sweep_stop_event))
    try:
        yield
    finally:
        sweep_stop_event.set()
        try:
            await sweep_task
        except Exception:
            pass


app = FastAPI(
    title="ASAP Campus SOS API",
    description="Campus Safety and Emergency Response Backend",
    version="1.0.0",
    lifespan=lifespan,
)

def get_allowed_origins() -> List[str]:
    raw = os.getenv("ALLOWED_ORIGINS", "").strip()
    if not raw:
        return []
    origins: List[str] = []
    for entry in raw.split(","):
        cleaned = entry.strip().rstrip("/")
        if cleaned and cleaned != "*":
            origins.append(cleaned)
    return origins


class DynamicEnvCORSMiddleware(CORSMiddleware):
    """Enforce ALLOWED_ORIGINS dynamically (default: same-origin only, no credentials)."""

    def is_allowed_origin(self, origin: str) -> bool:
        return origin.rstrip("/") in get_allowed_origins()


# Restrict CORS to explicitly allowlisted origins (same-origin by default)
app.add_middleware(
    DynamicEnvCORSMiddleware,
    allow_origins=[],
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)

# High-contrast colors and phonetic words for 10-meter Visual OTP handshake
OTP_COLORS = [
    "#FFBF00",  # Amber
    "#FF4500",  # Orange-Red
    "#00E5FF",  # Cyan
    "#76FF03",  # Neon Green
    "#FF007F",  # Rose Pink
    "#FFD700",  # Gold
    "#00FF7F",  # Spring Green
]

OTP_ADJECTIVES = ["AMBER", "BLUE", "CRIMSON", "GOLDEN", "JADE", "SILVER", "SOLAR", "RAPID"]
OTP_NOUNS = ["FALCON", "BEACON", "EAGLE", "TIGER", "SHIELD", "HARBOR", "ORBIT", "ARROW"]


def generate_visual_otp():
    color = random.choice(OTP_COLORS)
    code = f"{random.choice(OTP_ADJECTIVES)} {random.choice(OTP_NOUNS)}"
    return color, code


@app.get("/health", tags=["System"])
def health_check():
    return {"status": "ASAP backend alive"}


@app.get("/health/ready", tags=["System"])
def readiness_check():
    """
    Lightweight readiness check reporting coarse DB & Redis status (cached ~10s).
    Never exposes credentials, URLs, or exception tracebacks.
    """
    global _readiness_cache
    now = time.monotonic()

    with _readiness_lock:
        if _readiness_cache is not None:
            cached_at, cached_code, cached_body = _readiness_cache
            if (now - cached_at) < READINESS_CACHE_TTL_SECONDS:
                return JSONResponse(status_code=cached_code, content=cached_body)

    db_state = db.check_supabase_ready()
    redis_state = redis_geo.check_redis_ready()

    if auth.is_test_mock_mode():
        is_ready = True
    else:
        is_ready = db_state == "ok" and redis_state != "unavailable"

    http_code = status.HTTP_200_OK if is_ready else status.HTTP_503_SERVICE_UNAVAILABLE
    payload: Dict[str, Any] = {
        "status": "ready" if is_ready else "degraded",
        "checks": {
            "database": db_state,
            "redis": redis_state,
        },
    }

    with _readiness_lock:
        _readiness_cache = (time.monotonic(), http_code, payload)

    return JSONResponse(status_code=http_code, content=payload)


@app.post(
    "/api/v1/auth/login",
    response_model=LoginResponse,
    tags=["Auth"],
)
def login(payload: LoginRequest, request: Request):
    user_id = payload.user_id.strip()
    client_ip = auth.extract_client_ip(request)

    allowed, retry_after = auth.login_rate_limiter.check_allowed(user_id, client_ip)
    if not allowed:
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail="Too many failed login attempts. Please try again later.",
            headers={"Retry-After": str(retry_after)},
        )

    user_record = db.get_user_by_reg_id(user_id) if user_id else None
    stored_hash = user_record.get("password_hash") if user_record else None
    password_ok = auth.verify_secret(stored_hash, payload.password)

    if (
        not user_id
        or user_record is None
        or not password_ok
        or user_record.get("role") not in auth.VALID_AUTH_ROLES
    ):
        if user_id:
            auth.login_rate_limiter.record_failure(user_id, client_ip)
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid credentials",
        )

    auth.login_rate_limiter.record_success(user_id)
    campus_id = user_record.get("campus_id")
    role = user_record["role"]
    token = auth.create_access_token(
        user_record["campus_reg_id"],
        role,
        campus_id=campus_id,
    )
    return LoginResponse(
        access_token=token,
        role=role,
        user_id=user_record["campus_reg_id"],
        campus_id=campus_id,
        offline_pin_bundle=(
            user_record.get("offline_pin_bundle") if role == "student" else None
        ),
    )


def _maybe_enroll_offline_bundle(
    student_id: str,
    user_info: Optional[Dict[str, Any]],
    candidate_pin: str,
    matched_kind: str,
) -> Optional[str]:
    """
    Lazily generate/upgrade a student's salted offline PBKDF2 bundle on an
    online PIN check if their DB row pre-dated Migration 006.
    """
    if user_info is None:
        return None
    raw_existing = user_info.get("offline_pin_bundle")
    has_slot = False
    if raw_existing:
        try:
            parsed = json.loads(raw_existing) if isinstance(raw_existing, str) else raw_existing
            if isinstance(parsed, dict) and isinstance(parsed.get(matched_kind), dict):
                has_slot = True
        except Exception:
            pass
    if has_slot:
        return None

    updated = auth.build_offline_pin_bundle(
        student_id,
        real_pin=candidate_pin if matched_kind == "real" else None,
        duress_pin=candidate_pin if matched_kind == "duress" else None,
        existing_bundle_json=raw_existing if isinstance(raw_existing, str) else None,
    )
    if updated:
        db.update_user_offline_pin_bundle(student_id, updated)
    return updated


def _verify_student_pin_with_rate_limit(
    student_id: str,
    candidate_pin: str,
) -> Tuple[str, Optional[str]]:
    """
    Shared constant-time PIN verification with 5-attempt/10-minute per-student lockout.
    Returns (match_kind, newly_enrolled_offline_bundle) on match; raises 429 or 403 otherwise.
    """
    allowed, retry_after = auth.pin_rate_limiter.check_allowed(student_id)
    if not allowed:
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail="Too many failed PIN attempts. Please try again later.",
            headers={"Retry-After": str(retry_after)},
        )

    user_info = db.get_user_by_reg_id(student_id)
    pin_match = auth.verify_student_pin(user_info, candidate_pin)
    if pin_match in ("real", "duress"):
        auth.pin_rate_limiter.record_success(student_id)
        enrolled_bundle = _maybe_enroll_offline_bundle(
            student_id, user_info, candidate_pin, pin_match
        )
        return pin_match, enrolled_bundle

    auth.pin_rate_limiter.record_failure(student_id)
    raise HTTPException(
        status_code=status.HTTP_403_FORBIDDEN,
        detail="Invalid PIN",
    )


def _authorize_student_cancel_or_duress(
    student_id: str,
    target_id: str,
    *,
    pin: Optional[str] = None,
    offline_proof: Optional[Dict[str, Any]] = None,
) -> Tuple[str, Optional[str]]:
    """
    Authenticate a student cancel/duress request via plaintext PIN (live entry) or a
    PIN-unlocked HMAC offline proof (delayed reconnect sync). Never trusts a bare JWT.
    """
    if pin is not None:
        return _verify_student_pin_with_rate_limit(student_id, pin)

    allowed, retry_after = auth.pin_rate_limiter.check_allowed(student_id)
    if not allowed:
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail="Too many failed PIN attempts. Please try again later.",
            headers={"Retry-After": str(retry_after)},
        )

    user_info = db.get_user_by_reg_id(student_id)
    matched = (
        auth.verify_offline_proof(
            user_info,
            student_id=student_id,
            target_id=target_id,
            proof=offline_proof,
        )
        if offline_proof is not None
        else None
    )
    if matched in ("real", "duress"):
        auth.pin_rate_limiter.record_success(student_id)
        return matched, None

    auth.pin_rate_limiter.record_failure(student_id)
    raise HTTPException(
        status_code=status.HTTP_403_FORBIDDEN,
        detail="Invalid PIN",
    )


@app.post(
    "/api/v1/auth/verify-pin",
    response_model=PinVerifyResponse,
    tags=["Auth"],
)
def verify_pin(
    payload: PinVerifyRequest,
    response: Response,
    current_user: Dict[str, Any] = Depends(auth.require_role("student")),
):
    student_id = current_user["sub"]
    pin_match, enrolled_bundle = _verify_student_pin_with_rate_limit(
        student_id, payload.pin
    )
    if enrolled_bundle:
        response.headers["X-ASAP-Offline-Bundle"] = enrolled_bundle
    if pin_match == "real":
        return PinVerifyResponse(action="STOP_ALL")
    return PinVerifyResponse(action="FAKE_CANCEL_CONTINUE_SILENTLY")


def _resolve_fcm_target_id(
    current_user: Dict[str, Any],
    requested_id: Optional[str],
    action: str,
) -> str:
    """Resolve and authorize the target campus_reg_id for FCM register/unregister."""
    caller_id = current_user["sub"]
    caller_role = current_user["role"]
    target_id = requested_id.strip() if requested_id is not None else caller_id

    if not target_id:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid campus_reg_id",
        )

    if caller_role == "guard" and target_id != caller_id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail=f"Guards can only {action} their own FCM token",
        )
    return target_id


@app.post(
    "/api/v1/users/fcm-token",
    response_model=FcmTokenRegisterResponse,
    tags=["Users"],
)
def register_fcm_token(
    payload: FcmTokenRegisterRequest,
    current_user: Dict[str, Any] = Depends(auth.require_role("guard", "admin")),
):
    target_id = _resolve_fcm_target_id(current_user, payload.campus_reg_id, "register")

    if current_user["role"] == "guard" and payload.role is not None and payload.role != "guard":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Guards cannot specify another role",
        )

    updated = db.upsert_user_fcm_token(
        campus_reg_id=target_id,
        fcm_token=payload.fcm_token,
    )
    if updated is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"User {target_id} not found",
        )

    return FcmTokenRegisterResponse(
        status="registered",
        campus_reg_id=updated["campus_reg_id"],
        role=updated["role"],
    )


@app.delete(
    "/api/v1/users/fcm-token",
    response_model=FcmTokenRegisterResponse,
    tags=["Users"],
)
def unregister_fcm_token(
    campus_reg_id: Optional[str] = None,
    current_user: Dict[str, Any] = Depends(auth.require_role("guard", "admin")),
):
    target_id = _resolve_fcm_target_id(current_user, campus_reg_id, "unregister")

    cleared = db.clear_user_fcm_token(target_id)
    if cleared is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"User {target_id} not found",
        )

    return FcmTokenRegisterResponse(
        status="unregistered",
        campus_reg_id=cleared["campus_reg_id"],
        role=cleared["role"],
    )


def _resolve_student_fcm_target_id(
    current_user: Dict[str, Any],
    requested_id: Optional[str],
    action: str,
) -> str:
    """Resolve and validate that a student only mutates their own FCM token."""
    caller_id = current_user["sub"]
    if requested_id is None:
        return caller_id
    target_id = requested_id.strip()
    if not target_id:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid campus_reg_id",
        )
    if target_id != caller_id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail=f"Students can only {action} their own FCM token",
        )
    return target_id


@app.post(
    "/api/v1/student/fcm-token",
    response_model=FcmTokenRegisterResponse,
    tags=["Users"],
)
def register_student_fcm_token(
    payload: FcmTokenRegisterRequest,
    current_user: Dict[str, Any] = Depends(auth.require_role("student")),
):
    target_id = _resolve_student_fcm_target_id(
        current_user,
        payload.campus_reg_id,
        "register",
    )
    if payload.role is not None and payload.role != "student":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Students cannot specify another role",
        )

    updated = db.upsert_user_fcm_token(
        campus_reg_id=target_id,
        fcm_token=payload.fcm_token,
    )
    if updated is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"User {target_id} not found",
        )

    return FcmTokenRegisterResponse(
        status="registered",
        campus_reg_id=updated["campus_reg_id"],
        role=updated["role"],
    )


@app.delete(
    "/api/v1/student/fcm-token",
    response_model=FcmTokenRegisterResponse,
    tags=["Users"],
)
def unregister_student_fcm_token(
    campus_reg_id: Optional[str] = None,
    current_user: Dict[str, Any] = Depends(auth.require_role("student")),
):
    target_id = _resolve_student_fcm_target_id(
        current_user,
        campus_reg_id,
        "unregister",
    )

    cleared = db.clear_user_fcm_token(target_id)
    if cleared is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"User {target_id} not found",
        )

    return FcmTokenRegisterResponse(
        status="unregistered",
        campus_reg_id=cleared["campus_reg_id"],
        role=cleared["role"],
    )


STALE_LOCATION_AGE_THRESHOLD_SECONDS = 60


def classify_location_status(
    *,
    latitude: Optional[float],
    longitude: Optional[float],
    location_source: Optional[str],
    location_age_seconds: Optional[int],
) -> Tuple[str, Optional[int], Optional[str]]:
    """
    Server-authoritative location classification.
    - 'unavailable' when coordinates are omitted or source == 'unavailable'
    - 'stale' when source == 'last_known' or age > 60 seconds
    - 'live' otherwise
    """
    if latitude is None or longitude is None or location_source == "unavailable":
        return "unavailable", None, "unavailable"

    resolved_source = location_source or "live"
    if (
        resolved_source == "last_known"
        or (
            location_age_seconds is not None
            and location_age_seconds > STALE_LOCATION_AGE_THRESHOLD_SECONDS
        )
    ):
        return "stale", location_age_seconds, resolved_source

    return "live", location_age_seconds, resolved_source


def _build_trigger_response_from_record(record: Dict[str, Any]) -> SOSTriggerResponse:
    haven_dict = record.get("nearest_haven")
    haven_obj = NearestHavenResponse(**haven_dict) if haven_dict else None
    return SOSTriggerResponse(
        incident_id=record["incident_id"],
        status=record["status"],
        visual_otp_color=record["visual_otp_color"],
        visual_otp_code=record["visual_otp_code"],
        nearest_haven=haven_obj,
        location_status=record.get("location_status") or "live",
        location_age_seconds=record.get("location_age_seconds"),
    )


def _dispatch_emergency_push_bg(
    campus_id: str,
    incident_record: Dict[str, Any],
) -> None:
    """Look up campus responder FCM tokens and dispatch emergency push off the request path."""
    incident_id = incident_record["incident_id"]
    try:
        responder_tokens = db.get_responder_fcm_tokens(campus_id=campus_id)
        if responder_tokens:
            print(
                f"[ASAP FCM] Dispatching emergency push for {incident_id} "
                f"to {len(responder_tokens)} responder token(s)."
            )
            logger.info(
                "Dispatching FCM emergency push for %s to %d responder token(s).",
                incident_id,
                len(responder_tokens),
            )
            fcm_service.send_emergency_push(responder_tokens, incident_record)
        else:
            print(
                f"[ASAP FCM] No responder FCM tokens registered for {incident_id}; push skipped."
            )
            logger.info("No responder FCM tokens registered for %s.", incident_id)
    except Exception as exc:
        logger.warning("Failed background FCM push for %s: %s", incident_id, exc)
        print(f"[ASAP FCM] Failed background FCM push for {incident_id}: {exc}")


@app.post(
    "/api/v1/sos/trigger",
    response_model=SOSTriggerResponse,
    status_code=status.HTTP_201_CREATED,
    tags=["SOS"],
)
def trigger_sos(
    payload: SOSTriggerRequest,
    background_tasks: BackgroundTasks,
    current_user: Dict[str, Any] = Depends(auth.require_role("student")),
):
    student_id = current_user["sub"]
    campus_id = auth.require_user_campus(current_user)
    if payload.user_id is not None and payload.user_id.strip() != student_id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Cannot trigger SOS for another user",
        )

    client_sos_id = (
        payload.client_sos_id.strip()
        if payload.client_sos_id and payload.client_sos_id.strip()
        else None
    )

    location_status, resolved_age_seconds, resolved_source = classify_location_status(
        latitude=payload.latitude,
        longitude=payload.longitude,
        location_source=payload.location_source,
        location_age_seconds=payload.location_age_seconds,
    )

    if client_sos_id is not None:
        existing_incident = db.get_incident_by_client_sos_id(student_id, client_sos_id)
        if existing_incident is not None:
            return JSONResponse(
                status_code=status.HTTP_200_OK,
                content=_build_trigger_response_from_record(existing_incident).model_dump(),
            )
        if db.is_client_sos_cancelled(student_id, client_sos_id):
            cancelled_resp = SOSTriggerResponse(
                incident_id=f"CANCELLED_{client_sos_id}",
                status="RESOLVED",
                visual_otp_color="#1F6F3D",
                visual_otp_code="RESOLVED SAFE",
                nearest_haven=None,
                location_status=location_status,
                location_age_seconds=resolved_age_seconds,
            )
            return JSONResponse(
                status_code=status.HTTP_200_OK,
                content=cancelled_resp.model_dump(),
            )

    campus = db.get_campus(campus_id)
    if campus is None or not campus.get("is_active", True):
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Campus '{campus_id}' is not configured or active.",
        )

    incident_id = f"INC_{uuid.uuid4().hex[:8].upper()}"

    nearest_haven_dict: Optional[dict] = None

    if location_status != "unavailable" and payload.latitude is not None and payload.longitude is not None:
        # Load sanctuary metadata for this campus only and query sanctuaries:{campus_id}
        sanctuary_lookup = db.get_sanctuaries_map(campus_id=campus_id)
        nearby_havens = redis_geo.find_nearby_sanctuaries_redis(
            lat=payload.latitude,
            lon=payload.longitude,
            campus_id=campus_id,
            max_radius_m=float(campus.get("radius_m", 500.0)),
            min_radius_m=float(campus.get("min_radius_m", 0.0)),
            sanctuary_lookup=sanctuary_lookup,
        )

        if nearby_havens:
            best = nearby_havens[0]
            nearest_haven_dict = {
                "id": best["id"],
                "name": best["name"],
                "distance_m": best["distance_m"],
                "latitude": best["latitude"],
                "longitude": best["longitude"],
            }

    otp_color, otp_code = generate_visual_otp()
    created_at = payload.timestamp or datetime.now(timezone.utc).isoformat()
    created_dt = db._parse_iso_utc(created_at) or datetime.now(timezone.utc)
    ack_deadline_at = (created_dt + timedelta(seconds=get_sos_ack_timeout_seconds())).isoformat()
    initial_status = "DURESS_ACTIVE" if payload.is_duress else "ACTIVE"
    user_info = db.get_user_by_reg_id(student_id) or {}

    incident_record = {
        "incident_id": incident_id,
        "user_id": student_id,
        "client_sos_id": client_sos_id,
        "user_name": user_info.get("full_name", "Campus Student"),
        "campus_id": campus_id,
        "latitude": payload.latitude if location_status != "unavailable" else None,
        "longitude": payload.longitude if location_status != "unavailable" else None,
        "location_status": location_status,
        "location_source": resolved_source,
        "location_age_seconds": resolved_age_seconds,
        "location_accuracy_m": (
            payload.location_accuracy_m if location_status != "unavailable" else None
        ),
        "battery_level": payload.battery_level,
        "status": initial_status,
        "is_duress": payload.is_duress,
        "ack_deadline_at": ack_deadline_at,
        "unacked_escalated_at": None,
        "visual_otp_color": otp_color,
        "visual_otp_code": otp_code,
        "nearest_haven": nearest_haven_dict,
        "created_at": created_at,
        "audio_evidence": [],
    }

    persisted_record, created = db.create_incident(incident_record)
    if not created:
        return JSONResponse(
            status_code=status.HTTP_200_OK,
            content=_build_trigger_response_from_record(persisted_record).model_dump(),
        )

    # Dispatch high-priority FCM wake push (and query tokens) off the request path
    background_tasks.add_task(
        _dispatch_emergency_push_bg,
        campus_id,
        persisted_record,
    )

    return _build_trigger_response_from_record(persisted_record)


@app.post(
    "/api/v1/sos/{incident_id}/audio",
    response_model=AudioUploadResponse,
    tags=["SOS"],
)
async def upload_audio_evidence(
    incident_id: str,
    file: UploadFile = File(...),
    chunk_index: int = Form(...),
    sha256_hash: str = Form(...),
    recorded_at: str = Form(...),
    current_user: Dict[str, Any] = Depends(auth.require_role("student")),
):
    incident = db.get_incident(incident_id)
    if incident is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )
    if incident["user_id"] != current_user["sub"]:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to upload audio for this incident",
        )

    audio_bytes = await file.read()
    server_hash = hashlib.sha256(audio_bytes).hexdigest()
    hash_verified = server_hash.lower() == sha256_hash.strip().lower()

    try:
        storage_path = db.save_audio_evidence(
            incident_id=incident_id,
            chunk_index=chunk_index,
            audio_bytes=audio_bytes,
            sha256_hash=server_hash,
            hash_verified=hash_verified,
            recorded_at=recorded_at,
        )
    except db.AudioConflictError as exc:
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail=str(exc),
        ) from exc

    is_closed = (
        incident.get("status") in ("RESOLVED", "CANCELLED")
        or incident.get("lifecycle_state") == "resolved"
    )
    return AudioUploadResponse(
        status="saved",
        incident_id=incident_id,
        chunk_index=chunk_index,
        storage_path=storage_path,
        hash_verified=hash_verified,
        incident_closed=is_closed,
    )


def _authorize_responder_incident(
    incident_id: str,
    current_user: Dict[str, Any],
    *,
    action_label: str = "access",
) -> Dict[str, Any]:
    incident = db.get_incident(incident_id)
    if incident is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )
    if current_user["role"] == "guard":
        guard_campus = auth.require_user_campus(current_user)
        if incident.get("campus_id") != guard_campus:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail=f"Not authorized to {action_label} for another campus",
            )
    return incident


def _dispatch_campus_fcm_task(
    *,
    campus_id: Optional[str],
    incident_id: str,
    push_fn: Any,
    push_kwargs: Dict[str, Any],
    exclude_user_ids: Optional[Sequence[str]] = None,
) -> None:
    try:
        if exclude_user_ids:
            responder_tokens = db.get_responder_fcm_tokens(
                campus_id=campus_id,
                exclude_user_ids=exclude_user_ids,
            )
        else:
            responder_tokens = db.get_responder_fcm_tokens(campus_id=campus_id)
        if responder_tokens:
            push_fn(
                responder_tokens,
                incident_id=incident_id,
                **push_kwargs,
            )
    except Exception as exc:
        logger.warning("Failed to dispatch FCM push for %s: %s", incident_id, exc)


def _queue_campus_fcm(
    background_tasks: BackgroundTasks,
    *,
    campus_id: Optional[str],
    incident_id: str,
    push_fn: Any,
    exclude_user_ids: Optional[Sequence[str]] = None,
    **push_kwargs: Any,
) -> None:
    background_tasks.add_task(
        _dispatch_campus_fcm_task,
        campus_id=campus_id,
        incident_id=incident_id,
        push_fn=push_fn,
        push_kwargs=push_kwargs,
        exclude_user_ids=exclude_user_ids,
    )


def _dispatch_user_fcm_task(
    *,
    user_id: str,
    incident_id: str,
    push_fn: Any,
    push_kwargs: Dict[str, Any],
) -> None:
    try:
        user_tokens = db.get_user_fcm_tokens([user_id])
        if user_tokens:
            push_fn(
                user_tokens,
                incident_id=incident_id,
                **push_kwargs,
            )
    except Exception as exc:
        logger.warning(
            "Failed to dispatch targeted user FCM push for %s (%s): %s",
            user_id,
            incident_id,
            exc,
        )


def _queue_user_fcm(
    background_tasks: BackgroundTasks,
    *,
    user_id: str,
    incident_id: str,
    push_fn: Any,
    **push_kwargs: Any,
) -> None:
    background_tasks.add_task(
        _dispatch_user_fcm_task,
        user_id=user_id,
        incident_id=incident_id,
        push_fn=push_fn,
        push_kwargs=push_kwargs,
    )


def _conflict_response_for_incident(
    incident: Dict[str, Any],
    *,
    expected_state: str,
) -> JSONResponse:
    cur_state = incident.get("lifecycle_state") or "triggered"
    cur_status = incident.get("status") or "ACTIVE"
    ack_by = incident.get("acknowledged_by")
    resolved_outcome = incident.get("resolved_outcome")
    resolved_by = incident.get("resolved_by")

    if cur_state == "resolved" or cur_status in ("RESOLVED", "CANCELLED"):
        if resolved_outcome == "student_cancelled":
            return JSONResponse(
                status_code=status.HTTP_409_CONFLICT,
                content={
                    "detail": "Cancelled by student",
                    "conflict_reason": "student_cancelled",
                    "lifecycle_state": "resolved",
                    "resolved_outcome": "student_cancelled",
                    "resolved_by": resolved_by,
                    "acknowledged_by": ack_by,
                },
            )
        return JSONResponse(
            status_code=status.HTTP_409_CONFLICT,
            content={
                "detail": (
                    f"Incident already resolved ({resolved_outcome})"
                    if resolved_outcome
                    else "Incident already resolved"
                ),
                "conflict_reason": "already_resolved",
                "lifecycle_state": "resolved",
                "resolved_outcome": resolved_outcome,
                "resolved_by": resolved_by,
                "acknowledged_by": ack_by,
            },
        )

    if expected_state == "triggered" and cur_state in ("acknowledged", "responding"):
        owner = ack_by or "another guard"
        return JSONResponse(
            status_code=status.HTTP_409_CONFLICT,
            content={
                "detail": f"Already acknowledged by {owner}",
                "conflict_reason": "already_acknowledged",
                "lifecycle_state": cur_state,
                "acknowledged_by": owner,
            },
        )

    if expected_state == "acknowledged" and cur_state == "triggered":
        return JSONResponse(
            status_code=status.HTTP_409_CONFLICT,
            content={
                "detail": "Incident must be acknowledged before marking en route",
                "conflict_reason": "not_acknowledged",
                "lifecycle_state": cur_state,
                "acknowledged_by": ack_by,
            },
        )

    if expected_state == "acknowledged" and cur_state == "responding":
        return JSONResponse(
            status_code=status.HTTP_409_CONFLICT,
            content={
                "detail": "Incident is already marked en route",
                "conflict_reason": "already_responding",
                "lifecycle_state": cur_state,
                "acknowledged_by": ack_by,
            },
        )

    if expected_state == "resolve_request":
        if bool(incident.get("is_duress")) or cur_status == "DURESS_ACTIVE":
            return JSONResponse(
                status_code=status.HTTP_409_CONFLICT,
                content={
                    "detail": "Duress incident requires admin closure; cannot send resolve prompt to student.",
                    "conflict_reason": "duress_active",
                    "lifecycle_state": cur_state,
                    "acknowledged_by": ack_by,
                },
            )
        if incident.get("resolve_request_status") == "pending":
            return JSONResponse(
                status_code=status.HTTP_409_CONFLICT,
                content={
                    "detail": "Confirmation is already pending from the student.",
                    "conflict_reason": "resolve_request_pending",
                    "lifecycle_state": cur_state,
                    "acknowledged_by": ack_by,
                },
            )
        if (
            bool(incident.get("needs_admin_review"))
            and incident.get("needs_admin_review_reason") != "unacknowledged_timeout"
        ):
            return JSONResponse(
                status_code=status.HTTP_409_CONFLICT,
                content={
                    "detail": "Incident is flagged for admin review; only an admin can close it.",
                    "conflict_reason": "needs_admin_review",
                    "lifecycle_state": cur_state,
                    "acknowledged_by": ack_by,
                },
            )
        return JSONResponse(
            status_code=status.HTTP_409_CONFLICT,
            content={
                "detail": "Incident must be acknowledged or en route before requesting resolve.",
                "conflict_reason": "not_acknowledged",
                "lifecycle_state": cur_state,
                "acknowledged_by": ack_by,
            },
        )

    return JSONResponse(
        status_code=status.HTTP_409_CONFLICT,
        content={
            "detail": "Incident must be marked en route before resolving",
            "conflict_reason": "not_responding",
            "lifecycle_state": cur_state,
            "acknowledged_by": ack_by,
        },
    )


def _is_masked_duress_requester(
    incident: Dict[str, Any],
    current_user: Dict[str, Any],
) -> bool:
    if current_user.get("role") != "guard":
        return False
    uid = (current_user.get("sub") or "").strip()
    if not uid:
        return False
    return uid in db._get_masked_guard_ids(incident)


def _masked_resolved_snapshot(incident: Dict[str, Any]) -> Dict[str, Any]:
    out = dict(incident)
    cutoff_ts = (
        incident.get("duress_masked_at")
        or incident.get("resolved_at")
        or incident.get("admin_closed_at")
    )
    out["status"] = "RESOLVED"
    out["lifecycle_state"] = "resolved"
    out["is_duress"] = False
    out["resolve_request_status"] = "confirmed"
    out["resolve_request_expires_at"] = None
    out["resolve_responded_at"] = cutoff_ts
    out["resolved_by"] = incident.get("resolved_by") or incident.get("user_id")
    out["resolved_at"] = cutoff_ts
    out["resolved_outcome"] = (
        incident.get("duress_masked_outcome")
        or incident.get("resolved_outcome")
        or "student_cancelled"
    )
    out["resolved_note"] = incident.get("resolve_requested_note")
    out["needs_admin_review"] = False
    out["needs_admin_review_reason"] = None
    out["needs_admin_review_at"] = None
    return out


def _build_transition_response(
    updated: Dict[str, Any],
    *,
    actor_id: str,
) -> IncidentTransitionResponse:
    return IncidentTransitionResponse(
        incident_id=updated.get("incident_id") or updated["id"],
        status=updated["status"],
        lifecycle_state=updated["lifecycle_state"],
        actor_id=actor_id,
        is_original_handler=(updated.get("acknowledged_by") == actor_id),
        acknowledged_by=updated.get("acknowledged_by"),
        acknowledged_at=updated.get("acknowledged_at"),
        responding_by=updated.get("responding_by"),
        responding_at=updated.get("responding_at"),
        resolved_by=updated.get("resolved_by"),
        resolved_at=updated.get("resolved_at"),
        resolved_outcome=updated.get("resolved_outcome"),
        resolved_note=updated.get("resolved_note"),
        resolve_request_status=updated.get("resolve_request_status") or "none",
        resolve_requested_by=updated.get("resolve_requested_by"),
        resolve_requested_at=updated.get("resolve_requested_at"),
        resolve_request_expires_at=updated.get("resolve_request_expires_at"),
        resolve_requested_outcome=updated.get("resolve_requested_outcome"),
        resolve_requested_note=updated.get("resolve_requested_note"),
        resolve_responded_at=updated.get("resolve_responded_at"),
        needs_admin_review=bool(updated.get("needs_admin_review", False)),
        needs_admin_review_reason=updated.get("needs_admin_review_reason"),
        needs_admin_review_at=updated.get("needs_admin_review_at"),
        admin_closed_by=updated.get("admin_closed_by"),
        admin_closed_at=updated.get("admin_closed_at"),
        admin_close_reason=updated.get("admin_close_reason"),
    )


@app.get(
    "/api/v1/sos/my-active",
    response_model=StudentMyActiveSosResponse,
    tags=["SOS"],
)
def get_my_active_sos(
    background_tasks: BackgroundTasks,
    incident_id: Optional[str] = None,
    current_user: Dict[str, Any] = Depends(auth.require_role("student")),
):
    _process_expired_resolve_requests(background_tasks=background_tasks)
    _process_unacknowledged_escalations(background_tasks=background_tasks)
    student_id = current_user["sub"]
    req_inc_id = incident_id.strip() if incident_id and incident_id.strip() else None
    active_inc, closed_inc_id = db.get_student_active_incident(
        student_id,
        requested_incident_id=req_inc_id,
    )
    if active_inc is None:
        return StudentMyActiveSosResponse(
            has_active_incident=False,
            explicitly_closed=closed_inc_id is not None,
            closed_incident_id=closed_inc_id,
        )

    req_status = active_inc.get("resolve_request_status") or "none"
    exp_iso = active_inc.get("resolve_request_expires_at")
    remaining_seconds: Optional[int] = None
    if req_status == "pending" and exp_iso:
        exp_dt = db._parse_iso_utc(exp_iso)
        if exp_dt is not None:
            now_dt = datetime.now(timezone.utc)
            remaining_seconds = max(0, math.ceil((exp_dt - now_dt).total_seconds()))

    haven_raw = active_inc.get("nearest_haven")
    nearest_haven = NearestHavenResponse(**haven_raw) if isinstance(haven_raw, dict) else None
    resolve_view = StudentResolveRequestView(
        status=req_status,
        requested_at=active_inc.get("resolve_requested_at"),
        expires_at=exp_iso,
        remaining_seconds=remaining_seconds,
    )
    return StudentMyActiveSosResponse(
        has_active_incident=True,
        explicitly_closed=False,
        closed_incident_id=None,
        incident_id=active_inc.get("incident_id") or active_inc.get("id"),
        client_sos_id=active_inc.get("client_sos_id"),
        status="ACTIVE",
        lifecycle_state=active_inc.get("lifecycle_state") or "triggered",
        acknowledged_at=active_inc.get("acknowledged_at"),
        responding_at=active_inc.get("responding_at"),
        visual_otp_color=active_inc["visual_otp_color"],
        visual_otp_code=active_inc["visual_otp_code"],
        nearest_haven=nearest_haven,
        created_at=active_inc.get("created_at"),
        resolve_request=resolve_view,
    )


@app.get(
    "/api/v1/sos/{incident_id}/audio",
    response_model=List[AudioSignedChunkResponse],
    tags=["Security Portal"],
)
def list_incident_audio_chunks(
    incident_id: str,
    current_user: Dict[str, Any] = Depends(auth.require_role("guard", "admin")),
):
    incident = _authorize_responder_incident(
        incident_id,
        current_user,
        action_label="access audio",
    )
    chunks = db.list_incident_audio_signed_urls(incident_id)
    if _is_masked_duress_requester(incident, current_user):
        cutoff_dt = db._parse_iso_utc(
            incident.get("duress_masked_at")
            or incident.get("resolved_at")
            or incident.get("admin_closed_at")
        )
        if cutoff_dt is not None:
            filtered = []
            for chunk in chunks:
                rec_dt = db._parse_iso_utc(chunk.get("recorded_at"))
                if rec_dt is None or rec_dt <= cutoff_dt:
                    filtered.append(chunk)
            chunks = filtered
    return [AudioSignedChunkResponse(**chunk) for chunk in chunks]


@app.post(
    "/api/v1/sos/{incident_id}/acknowledge",
    response_model=IncidentTransitionResponse,
    tags=["Lifecycle"],
)
def acknowledge_sos(
    incident_id: str,
    background_tasks: BackgroundTasks,
    current_user: Dict[str, Any] = Depends(auth.require_role("guard", "admin")),
):
    _process_expired_resolve_requests(background_tasks=background_tasks)
    _process_unacknowledged_escalations(background_tasks=background_tasks)
    incident = _authorize_responder_incident(
        incident_id,
        current_user,
        action_label="acknowledge incident",
    )
    if _is_masked_duress_requester(incident, current_user):
        return _conflict_response_for_incident(
            _masked_resolved_snapshot(incident),
            expected_state="triggered",
        )
    actor_id = current_user["sub"]
    updated, outcome = db.acknowledge_incident(
        incident_id,
        actor_id=actor_id,
        actor_role=current_user["role"],
    )
    if outcome == "not_found" or updated is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )
    if outcome == "conflict":
        return _conflict_response_for_incident(updated, expected_state="triggered")

    _queue_campus_fcm(
        background_tasks,
        campus_id=incident.get("campus_id"),
        incident_id=incident_id,
        push_fn=fcm_service.send_incident_update_push,
        exclude_user_ids=db._get_masked_guard_ids(updated),
        student_id=updated["user_id"],
        lifecycle_state="acknowledged",
        acknowledged_by=updated.get("acknowledged_by"),
        actor_id=actor_id,
        timestamp=updated.get("acknowledged_at"),
    )
    is_duress = (
        bool(updated.get("is_duress", False))
        or updated.get("status") == "DURESS_ACTIVE"
    )
    if not is_duress and updated.get("status") == "ACTIVE":
        _queue_user_fcm(
            background_tasks,
            user_id=updated["user_id"],
            incident_id=incident_id,
            push_fn=fcm_service.send_student_status_push,
            student_id=updated["user_id"],
            lifecycle_state="acknowledged",
            status_message="Guard has seen your alert",
            timestamp=updated.get("acknowledged_at"),
        )
    return _build_transition_response(updated, actor_id=actor_id)


@app.post(
    "/api/v1/sos/{incident_id}/en-route",
    response_model=IncidentTransitionResponse,
    tags=["Lifecycle"],
)
def en_route_sos(
    incident_id: str,
    background_tasks: BackgroundTasks,
    current_user: Dict[str, Any] = Depends(auth.require_role("guard", "admin")),
):
    _process_expired_resolve_requests(background_tasks=background_tasks)
    _process_unacknowledged_escalations(background_tasks=background_tasks)
    incident = _authorize_responder_incident(
        incident_id,
        current_user,
        action_label="update incident",
    )
    if _is_masked_duress_requester(incident, current_user):
        return _conflict_response_for_incident(
            _masked_resolved_snapshot(incident),
            expected_state="acknowledged",
        )
    actor_id = current_user["sub"]
    updated, outcome = db.mark_incident_responding(
        incident_id,
        actor_id=actor_id,
        actor_role=current_user["role"],
    )
    if outcome == "not_found" or updated is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )
    if outcome == "conflict":
        return _conflict_response_for_incident(updated, expected_state="acknowledged")

    _queue_campus_fcm(
        background_tasks,
        campus_id=incident.get("campus_id"),
        incident_id=incident_id,
        push_fn=fcm_service.send_incident_update_push,
        exclude_user_ids=db._get_masked_guard_ids(updated),
        student_id=updated["user_id"],
        lifecycle_state="responding",
        acknowledged_by=updated.get("acknowledged_by"),
        actor_id=actor_id,
        timestamp=updated.get("responding_at"),
    )
    is_duress = (
        bool(updated.get("is_duress", False))
        or updated.get("status") == "DURESS_ACTIVE"
    )
    if not is_duress and updated.get("status") == "ACTIVE":
        _queue_user_fcm(
            background_tasks,
            user_id=updated["user_id"],
            incident_id=incident_id,
            push_fn=fcm_service.send_student_status_push,
            student_id=updated["user_id"],
            lifecycle_state="responding",
            status_message="Guard is on the way",
            timestamp=updated.get("responding_at"),
        )
    return _build_transition_response(updated, actor_id=actor_id)


@app.post(
    "/api/v1/sos/{incident_id}/resolve-request",
    response_model=IncidentTransitionResponse,
    tags=["Lifecycle"],
)
def request_resolve_sos(
    incident_id: str,
    payload: ResolveIncidentRequest,
    background_tasks: BackgroundTasks,
    current_user: Dict[str, Any] = Depends(auth.require_role("guard")),
):
    _process_expired_resolve_requests(background_tasks=background_tasks)
    _process_unacknowledged_escalations(background_tasks=background_tasks)
    incident = _authorize_responder_incident(
        incident_id,
        current_user,
        action_label="request resolve",
    )
    if _is_masked_duress_requester(incident, current_user):
        return _conflict_response_for_incident(
            _masked_resolved_snapshot(incident),
            expected_state="resolve_request",
        )
    actor_id = current_user["sub"]
    now_dt = datetime.now(timezone.utc)
    now_iso = now_dt.isoformat()
    timeout_s = get_resolve_confirm_timeout_seconds()
    expires_at_iso = (now_dt + timedelta(seconds=timeout_s)).isoformat()

    updated, outcome = db.request_incident_resolve(
        incident_id,
        actor_id=actor_id,
        actor_role=current_user["role"],
        outcome=payload.outcome,
        note=payload.note,
        expires_at_iso=expires_at_iso,
        now_iso=now_iso,
    )
    if outcome == "not_found" or updated is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )
    if outcome == "conflict":
        return _conflict_response_for_incident(updated, expected_state="resolve_request")

    _queue_campus_fcm(
        background_tasks,
        campus_id=incident.get("campus_id"),
        incident_id=incident_id,
        push_fn=fcm_service.send_incident_update_push,
        student_id=updated["user_id"],
        lifecycle_state=updated.get("lifecycle_state", "responding"),
        acknowledged_by=updated.get("acknowledged_by"),
        actor_id=actor_id,
        timestamp=updated.get("resolve_requested_at"),
        resolve_request_status=updated.get("resolve_request_status"),
        resolve_requested_by=updated.get("resolve_requested_by"),
        resolve_request_expires_at=updated.get("resolve_request_expires_at"),
        needs_admin_review=bool(updated.get("needs_admin_review", False)),
        needs_admin_review_reason=updated.get("needs_admin_review_reason"),
    )
    is_duress = (
        bool(updated.get("is_duress", False))
        or updated.get("status") == "DURESS_ACTIVE"
    )
    if not is_duress:
        _queue_user_fcm(
            background_tasks,
            user_id=updated["user_id"],
            incident_id=incident_id,
            push_fn=fcm_service.send_student_resolve_request_push,
            student_id=updated["user_id"],
            requested_by=actor_id,
            requested_at=updated.get("resolve_requested_at"),
            expires_at=updated.get("resolve_request_expires_at"),
            outcome=updated.get("resolve_requested_outcome") or payload.outcome,
            note=updated.get("resolve_requested_note") or payload.note,
            timestamp=updated.get("resolve_requested_at"),
        )
    return _build_transition_response(updated, actor_id=actor_id)


@app.post(
    "/api/v1/sos/{incident_id}/resolve-request/respond",
    response_model=ResolveRequestRespondResponse,
    tags=["SOS"],
)
def respond_to_resolve_request(
    incident_id: str,
    payload: ResolveRequestRespondRequest,
    background_tasks: BackgroundTasks,
    response: Response,
    current_user: Dict[str, Any] = Depends(auth.require_role("student")),
):
    _process_expired_resolve_requests(background_tasks=background_tasks)
    student_id = current_user["sub"]
    incident = db.get_incident(incident_id)
    if incident is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )
    if incident["user_id"] != student_id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to respond to this incident",
        )

    if payload.decision == "reject":
        updated, outcome = db.respond_to_resolve_request(
            incident_id,
            student_id=student_id,
            decision="reject",
        )
        if outcome != "rejected" or updated is None:
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail="No active confirmation request to reject.",
            )
        _dispatch_needs_admin_review_alert(
            updated,
            reason="rejected_by_student",
            background_tasks=background_tasks,
        )
        return ResolveRequestRespondResponse(
            decision="reject",
            action="REJECTED",
            status="ACTIVE",
            incident_id=incident_id,
        )

    proof_dict = payload.offline_proof.model_dump() if payload.offline_proof else None
    pin_match = None
    enrolled_bundle = None
    if payload.pin is not None:
        pin_match, enrolled_bundle = _verify_student_pin_with_rate_limit(
            student_id,
            payload.pin,
        )
    elif proof_dict is not None:
        allowed, retry_after = auth.pin_rate_limiter.check_allowed(student_id)
        if not allowed:
            raise HTTPException(
                status_code=status.HTTP_429_TOO_MANY_REQUESTS,
                detail="Too many failed PIN attempts. Please try again later.",
                headers={"Retry-After": str(retry_after)},
            )
        user_info = db.get_user_by_reg_id(student_id)
        candidate_targets = [incident_id]
        if incident.get("client_sos_id"):
            candidate_targets.append(str(incident["client_sos_id"]))
        for cand_target in candidate_targets:
            pin_match = auth.verify_offline_proof(
                user_info,
                student_id=student_id,
                target_id=cand_target,
                proof=proof_dict,
            )
            if pin_match in ("real", "duress"):
                break
        if pin_match in ("real", "duress"):
            auth.pin_rate_limiter.record_success(student_id)
        else:
            auth.pin_rate_limiter.record_failure(student_id)
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Invalid PIN",
            )
    else:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="PIN or offline_proof is required to confirm.",
        )

    if enrolled_bundle:
        response.headers["X-ASAP-Offline-Bundle"] = enrolled_bundle

    updated, outcome = db.respond_to_resolve_request(
        incident_id,
        student_id=student_id,
        decision="confirm",
        pin_match=pin_match,
    )
    if outcome == "conflict":
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail="No resolve request found for this incident.",
        )

    if outcome == "late_reopened" and updated is not None:
        _dispatch_late_duress_reopen_push(updated, background_tasks=background_tasks)
        return ResolveRequestRespondResponse(
            decision="confirm",
            action="FAKE_CANCEL_CONTINUE_SILENTLY",
            status="ACTIVE",
            incident_id=incident_id,
        )

    if outcome == "duress" and updated is not None:
        masked_guard = updated.get("duress_masked_for_guard")
        campus_id = updated.get("campus_id")
        ts = updated.get("resolve_responded_at") or datetime.now(timezone.utc).isoformat()
        loc_ctx = _build_push_location_context(updated)

        def _dispatch_duress_split_pushes() -> None:
            try:
                if masked_guard:
                    req_tokens = db.get_user_fcm_tokens([masked_guard])
                    if req_tokens:
                        fcm_service.send_sos_cancelled_push(
                            req_tokens,
                            incident_id=incident_id,
                            student_id=student_id,
                            timestamp=ts,
                        )
                exclude_ids = [masked_guard] if masked_guard else []
                other_tokens = db.get_responder_fcm_tokens(
                    campus_id=campus_id,
                    exclude_user_ids=exclude_ids,
                )
                if other_tokens:
                    fcm_service.send_duress_escalated_push(
                        other_tokens,
                        incident_id=incident_id,
                        student_id=student_id,
                        lifecycle_state=updated.get("lifecycle_state", "responding"),
                        excluded_guard_id=masked_guard,
                        nearest_haven_name=loc_ctx["nearest_haven_name"],
                        location_status=loc_ctx["location_status"],
                        location_age_seconds=loc_ctx["location_age_seconds"],
                        location_summary=loc_ctx["location_summary"],
                        visual_otp_color=updated.get("visual_otp_color", "#FFBF00"),
                        visual_otp_code=updated.get("visual_otp_code", ""),
                        timestamp=ts,
                    )
            except Exception as exc:
                logger.warning("Failed to dispatch duress split push for %s: %s", incident_id, exc)

        background_tasks.add_task(_dispatch_duress_split_pushes)
        return ResolveRequestRespondResponse(
            decision="confirm",
            action="FAKE_CANCEL_CONTINUE_SILENTLY",
            status="ACTIVE",
            incident_id=incident_id,
        )

    if outcome == "duress_protected":
        return ResolveRequestRespondResponse(
            decision="confirm",
            action="FAKE_CANCEL_CONTINUE_SILENTLY",
            status="ACTIVE",
            incident_id=incident_id,
        )

    if outcome == "already_closed":
        if pin_match == "duress":
            return ResolveRequestRespondResponse(
                decision="confirm",
                action="FAKE_CANCEL_CONTINUE_SILENTLY",
                status="ACTIVE",
                incident_id=incident_id,
            )
        return ResolveRequestRespondResponse(
            decision="confirm",
            action="STOP_ALL",
            status="RESOLVED",
            incident_id=incident_id,
        )

    if updated is not None:
        _queue_campus_fcm(
            background_tasks,
            campus_id=updated.get("campus_id"),
            incident_id=incident_id,
            push_fn=fcm_service.send_sos_cancelled_push,
            student_id=student_id,
            timestamp=updated.get("resolved_at"),
        )
    return ResolveRequestRespondResponse(
        decision="confirm",
        action="STOP_ALL",
        status="RESOLVED",
        incident_id=incident_id,
    )


@app.post(
    "/api/v1/sos/{incident_id}/resolve",
    response_model=IncidentTransitionResponse,
    tags=["Lifecycle"],
)
def resolve_sos(
    incident_id: str,
    payload: ResolveIncidentRequest,
    background_tasks: BackgroundTasks,
    current_user: Dict[str, Any] = Depends(auth.require_role("guard", "admin")),
):
    if current_user.get("role") != "admin":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Guards cannot close an SOS directly; use /resolve-request. Student confirmation or admin closure is required.",
        )
    raise HTTPException(
        status_code=status.HTTP_403_FORBIDDEN,
        detail="Use POST /api/v1/sos/{incident_id}/admin-close with a required reason.",
    )


@app.post(
    "/api/v1/sos/{incident_id}/admin-close",
    response_model=IncidentTransitionResponse,
    tags=["Lifecycle"],
)
def admin_close_sos(
    incident_id: str,
    payload: AdminCloseIncidentRequest,
    background_tasks: BackgroundTasks,
    current_user: Dict[str, Any] = Depends(auth.require_role("admin")),
):
    _process_expired_resolve_requests(background_tasks=background_tasks)
    _process_unacknowledged_escalations(background_tasks=background_tasks)
    actor_id = current_user["sub"]
    updated, outcome = db.admin_close_incident(
        incident_id,
        actor_id=actor_id,
        reason=payload.reason,
        outcome=payload.outcome,
    )
    if outcome == "not_found" or updated is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )
    if outcome == "conflict":
        return _conflict_response_for_incident(updated, expected_state="responding")

    masked_guards_on_close = db._get_masked_guard_ids(updated)
    _queue_campus_fcm(
        background_tasks,
        campus_id=updated.get("campus_id"),
        incident_id=incident_id,
        push_fn=fcm_service.send_sos_cancelled_push,
        exclude_user_ids=masked_guards_on_close,
        student_id=updated["user_id"],
        timestamp=updated.get("admin_closed_at") or updated.get("resolved_at"),
    )
    was_duress = (
        bool(updated.get("is_duress", False))
        or updated.get("status") == "DURESS_ACTIVE"
        or bool(updated.get("duress_masked_for_guard"))
    )
    _queue_user_fcm(
        background_tasks,
        user_id=updated["user_id"],
        incident_id=incident_id,
        push_fn=fcm_service.send_student_sos_closed_push,
        student_id=updated["user_id"],
        closed_reason=updated.get("admin_closed_reason") or payload.reason,
        is_duress=was_duress,
        timestamp=updated.get("admin_closed_at") or updated.get("resolved_at"),
    )
    return _build_transition_response(updated, actor_id=actor_id)


def _apply_student_cancel_or_duress(
    *,
    background_tasks: BackgroundTasks,
    student_id: str,
    incident: Optional[Dict[str, Any]],
    pin_match: str,
    client_sos_id: Optional[str] = None,
) -> Tuple[str, str, Optional[str]]:
    resolved_incident_id = incident["incident_id"] if incident is not None else None
    resolved_client_sos_id = client_sos_id or (
        incident.get("client_sos_id") if incident is not None else None
    )

    if pin_match == "real":
        if incident is not None and (
            bool(incident.get("is_duress")) or incident.get("status") == "DURESS_ACTIVE"
        ):
            return "FAKE_CANCEL_CONTINUE_SILENTLY", "ACTIVE", resolved_incident_id
        if resolved_client_sos_id:
            db.record_cancelled_client_sos(student_id, resolved_client_sos_id)
        if resolved_incident_id is not None:
            updated, should_notify = db.cancel_incident_by_student(
                resolved_incident_id,
                student_id=student_id,
                is_duress=False,
            )
            if should_notify and updated is not None:
                _queue_campus_fcm(
                    background_tasks,
                    campus_id=incident.get("campus_id") if incident else None,
                    incident_id=resolved_incident_id,
                    push_fn=fcm_service.send_sos_cancelled_push,
                    student_id=student_id,
                    timestamp=updated.get("resolved_at"),
                )
        return "STOP_ALL", "RESOLVED", resolved_incident_id

    if resolved_incident_id is not None:
        updated_duress, reopened = db.cancel_incident_by_student(
            resolved_incident_id,
            student_id=student_id,
            is_duress=True,
        )
        if reopened and updated_duress is not None:
            _dispatch_late_duress_reopen_push(
                updated_duress,
                background_tasks=background_tasks,
            )
    return "FAKE_CANCEL_CONTINUE_SILENTLY", "ACTIVE", resolved_incident_id


@app.post(
    "/api/v1/sos/cancel-by-client",
    response_model=SOSCancelByClientResponse,
    tags=["SOS"],
)
def cancel_sos_by_client(
    payload: SOSCancelByClientRequest,
    background_tasks: BackgroundTasks,
    response: Response,
    current_user: Dict[str, Any] = Depends(auth.require_role("student")),
):
    student_id = current_user["sub"]
    client_sos_id = payload.client_sos_id.strip()
    if len(client_sos_id) < 4:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Invalid client_sos_id",
        )

    proof_dict = payload.offline_proof.model_dump() if payload.offline_proof else None
    pin_match, enrolled_bundle = _authorize_student_cancel_or_duress(
        student_id,
        client_sos_id,
        pin=payload.pin,
        offline_proof=proof_dict,
    )
    if enrolled_bundle:
        response.headers["X-ASAP-Offline-Bundle"] = enrolled_bundle

    incident = db.get_incident_by_client_sos_id(student_id, client_sos_id)
    action, result_status, incident_id = _apply_student_cancel_or_duress(
        background_tasks=background_tasks,
        student_id=student_id,
        incident=incident,
        pin_match=pin_match,
        client_sos_id=client_sos_id,
    )
    return SOSCancelByClientResponse(
        action=action,
        status=result_status,
        incident_id=incident_id,
    )


@app.post(
    "/api/v1/sos/{incident_id}/cancel",
    response_model=SOSCancelResponse,
    tags=["SOS"],
)
def cancel_sos(
    incident_id: str,
    payload: SOSCancelRequest,
    background_tasks: BackgroundTasks,
    response: Response,
    current_user: Dict[str, Any] = Depends(auth.require_role("student")),
):
    student_id = current_user["sub"]
    if payload.user_id is not None and payload.user_id.strip() != student_id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Cannot cancel SOS for another user",
        )

    incident = db.get_incident(incident_id)
    if incident is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )
    if incident["user_id"] != student_id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Not authorized to cancel this incident",
        )

    proof_dict = payload.offline_proof.model_dump() if payload.offline_proof else None
    pin_match, enrolled_bundle = _authorize_student_cancel_or_duress(
        student_id,
        incident_id,
        pin=payload.pin,
        offline_proof=proof_dict,
    )
    if enrolled_bundle:
        response.headers["X-ASAP-Offline-Bundle"] = enrolled_bundle

    normalized_incident = dict(incident)
    normalized_incident.setdefault("incident_id", incident_id)
    action, result_status, _ = _apply_student_cancel_or_duress(
        background_tasks=background_tasks,
        student_id=student_id,
        incident=normalized_incident,
        pin_match=pin_match,
    )
    return SOSCancelResponse(action=action, status=result_status)


@app.get(
    "/api/v1/sos/active",
    response_model=List[IncidentActiveResponse],
    tags=["Security Portal"],
)
def get_active_incidents(
    background_tasks: BackgroundTasks,
    campus_id: Optional[str] = None,
    current_user: Dict[str, Any] = Depends(auth.require_role("guard", "admin")),
):
    _process_expired_resolve_requests(background_tasks=background_tasks)
    _process_unacknowledged_escalations(background_tasks=background_tasks)
    requested_campus = campus_id.strip() if campus_id and campus_id.strip() else None
    if current_user["role"] == "guard":
        guard_campus = auth.require_user_campus(current_user)
        if requested_campus is not None and requested_campus != guard_campus:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Guards can only view incidents for their assigned campus",
            )
        target_campus_id: Optional[str] = guard_campus
    else:
        target_campus_id = requested_campus

    active_list = db.list_active_incidents(
        campus_id=target_campus_id,
        viewer_user_id=current_user["sub"],
        viewer_role=current_user["role"],
    )
    return [IncidentActiveResponse(**inc) for inc in active_list]


@app.get(
    "/api/v1/sanctuaries",
    response_model=List[SanctuaryResponse],
    tags=["Security Portal"],
)
def get_sanctuaries(
    campus_id: Optional[str] = None,
    current_user: Dict[str, Any] = Depends(auth.require_role("student", "guard", "admin")),
):
    requested_campus = campus_id.strip() if campus_id and campus_id.strip() else None
    if current_user["role"] in ("student", "guard"):
        user_campus = auth.require_user_campus(current_user)
        if requested_campus is not None and requested_campus != user_campus:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Cannot view sanctuaries for another campus",
            )
        target_campus_id: Optional[str] = user_campus
    else:
        target_campus_id = requested_campus

    sanctuaries_map = db.get_sanctuaries_map(campus_id=target_campus_id)
    return [SanctuaryResponse(**item) for item in sanctuaries_map.values()]


DEFAULT_MAP_MAX_ZOOM = 19


def get_map_tile_config() -> MapTileConfigResponse:
    """
    Build map tile layer config from MAP_TILE_URL, MAP_TILE_KEY, and MAP_TILE_ATTRIBUTION.
    Never logs MAP_TILE_KEY or resolved URLs, and never falls back to tile.openstreetmap.org.
    """
    raw_url = os.getenv("MAP_TILE_URL", "").strip()
    tile_key = os.getenv("MAP_TILE_KEY", "").strip()
    attribution = os.getenv("MAP_TILE_ATTRIBUTION", "").strip()

    raw_max_zoom = os.getenv("MAP_TILE_MAX_ZOOM", "").strip()
    max_zoom = DEFAULT_MAP_MAX_ZOOM
    if raw_max_zoom:
        try:
            parsed = int(raw_max_zoom)
            if 1 <= parsed <= 22:
                max_zoom = parsed
        except ValueError:
            pass

    if not raw_url:
        return MapTileConfigResponse(tile_url=None, attribution=attribution, maxZoom=max_zoom)

    if "{key}" in raw_url:
        if not tile_key:
            logger.warning("MAP_TILE_URL expects {key} placeholder, but MAP_TILE_KEY is not configured.")
            return MapTileConfigResponse(tile_url=None, attribution=attribution, maxZoom=max_zoom)
        resolved_url = raw_url.replace("{key}", tile_key)
    else:
        resolved_url = raw_url

    return MapTileConfigResponse(
        tile_url=resolved_url,
        attribution=attribution,
        maxZoom=max_zoom,
    )


@app.get(
    "/api/v1/campus/config",
    response_model=CampusConfigResponse,
    tags=["Campus Config"],
)
def get_campus_config(
    campus_id: Optional[str] = None,
    current_user: Dict[str, Any] = Depends(auth.require_role("student", "guard", "admin")),
):
    requested_campus = campus_id.strip() if campus_id and campus_id.strip() else None
    campus_row: Optional[Dict[str, Any]] = None

    if current_user["role"] in ("student", "guard"):
        user_campus = auth.require_user_campus(current_user)
        if requested_campus is not None and requested_campus != user_campus:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Cannot view configuration for another campus",
            )
        target_campus_id = user_campus
    else:
        target_campus_id = requested_campus or current_user.get("campus_id")
        if not target_campus_id:
            active_campuses = db.list_campuses(active_only=True)
            if not active_campuses:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="No campus is configured. Run python -m backend.scripts.seed_campus first.",
                )
            campus_row = active_campuses[0]
            target_campus_id = campus_row["id"]

    if campus_row is None:
        campus_row = db.get_campus(target_campus_id)

    if campus_row is None or not campus_row.get("is_active", True):
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=(
                f"Campus '{target_campus_id}' is not configured or active. "
                "Run python -m backend.scripts.seed_campus first."
            ),
        )

    sanctuaries_map = db.get_sanctuaries_map(campus_id=campus_row["id"])
    return CampusConfigResponse(
        campus_id=campus_row["id"],
        name=campus_row["name"],
        center_lat=campus_row["center_lat"],
        center_lon=campus_row["center_lon"],
        radius_m=campus_row.get("radius_m", 500.0),
        min_radius_m=campus_row.get("min_radius_m", 0.0),
        sanctuaries=[SanctuaryResponse(**item) for item in sanctuaries_map.values()],
        map=get_map_tile_config(),
    )


@app.get("/dashboard", include_in_schema=False)
def serve_dashboard():
    if not DASHBOARD_HTML_PATH.exists():
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Dashboard index.html not found",
        )
    return FileResponse(
        DASHBOARD_HTML_PATH,
        media_type="text/html",
        headers={
            "X-Content-Type-Options": "nosniff",
            "X-Frame-Options": "DENY",
            "Referrer-Policy": "no-referrer",
        },
    )
