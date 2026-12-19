from contextlib import asynccontextmanager
import hashlib
import logging
from pathlib import Path
import random
from datetime import datetime, timezone
from typing import List, Optional
import uuid

from fastapi import BackgroundTasks, FastAPI, File, Form, HTTPException, UploadFile, status
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse

from backend import db, fcm_service, redis_geo
from backend.schemas import (
    AudioUploadResponse,
    FcmTokenRegisterRequest,
    FcmTokenRegisterResponse,
    IncidentActiveResponse,
    NearestHavenResponse,
    SOSCancelRequest,
    SOSCancelResponse,
    SOSTriggerRequest,
    SOSTriggerResponse,
    SanctuaryResponse,
)

DASHBOARD_HTML_PATH = Path(__file__).resolve().parent.parent / "web" / "console" / "index.html"

logger = logging.getLogger(__name__)


@asynccontextmanager
async def lifespan(app: FastAPI):
    """Verify cloud connections and seed active sanctuaries into Upstash Redis GEO on boot."""
    supa_ready = db.get_supabase_client() is not None
    print(f"[ASAP Startup] Supabase PostgreSQL & Storage: {'CONNECTED' if supa_ready else 'IN-MEMORY FALLBACK'}")

    try:
        sanctuaries_map = db.get_sanctuaries_map()
        seeded = redis_geo.seed_sanctuaries_redis(list(sanctuaries_map.values()))
        if seeded:
            print(f"[ASAP Startup] Upstash Redis GEO: CONNECTED ({seeded} sanctuaries seeded)")
        else:
            print("[ASAP Startup] Upstash Redis GEO: FALLBACK (using local Haversine)")
    except Exception as exc:
        logger.warning("Startup Redis GEO seed skipped (%s).", exc)
        print(f"[ASAP Startup] Upstash Redis GEO: FALLBACK ({exc})")

    fcm_ready = fcm_service.is_fcm_ready()
    print(f"[ASAP Startup] Firebase FCM Admin: {'CONNECTED' if fcm_ready else 'FALLBACK (push disabled)'}")
    yield


app = FastAPI(
    title="ASAP Campus SOS API",
    description="Campus Safety and Emergency Response Backend",
    version="1.0.0",
    lifespan=lifespan,
)

# Enable CORS so local web dashboards and mobile clients can communicate
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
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


@app.post(
    "/api/v1/users/fcm-token",
    response_model=FcmTokenRegisterResponse,
    tags=["Users"],
)
def register_fcm_token(payload: FcmTokenRegisterRequest):
    db.upsert_user_fcm_token(
        campus_reg_id=payload.campus_reg_id,
        fcm_token=payload.fcm_token,
        role=payload.role,
        full_name=payload.full_name,
    )
    return FcmTokenRegisterResponse(
        status="registered",
        campus_reg_id=payload.campus_reg_id,
        role=payload.role,
    )


@app.post(
    "/api/v1/sos/trigger",
    response_model=SOSTriggerResponse,
    status_code=status.HTTP_201_CREATED,
    tags=["SOS"],
)
def trigger_sos(payload: SOSTriggerRequest, background_tasks: BackgroundTasks):
    incident_id = f"INC_{uuid.uuid4().hex[:8].upper()}"

    # Load sanctuary metadata and query Redis GEO (<10ms) with Haversine fallback
    sanctuary_lookup = db.get_sanctuaries_map()
    nearby_havens = redis_geo.find_nearby_sanctuaries_redis(
        lat=payload.latitude,
        lon=payload.longitude,
        max_radius_m=500.0,
        min_radius_m=0.0,
        sanctuary_lookup=sanctuary_lookup,
    )

    nearest_haven_obj: Optional[NearestHavenResponse] = None
    nearest_haven_dict: Optional[dict] = None

    if nearby_havens:
        best = nearby_havens[0]
        nearest_haven_dict = {
            "id": best["id"],
            "name": best["name"],
            "distance_m": best["distance_m"],
            "latitude": best["latitude"],
            "longitude": best["longitude"],
        }
        nearest_haven_obj = NearestHavenResponse(**nearest_haven_dict)

    otp_color, otp_code = generate_visual_otp()
    created_at = payload.timestamp or datetime.now(timezone.utc).isoformat()
    initial_status = "DURESS_ACTIVE" if payload.is_duress else "ACTIVE"
    user_info = db.get_user_by_reg_id(payload.user_id)

    incident_record = {
        "incident_id": incident_id,
        "user_id": payload.user_id,
        "user_name": user_info.get("full_name", "Campus Student"),
        "latitude": payload.latitude,
        "longitude": payload.longitude,
        "battery_level": payload.battery_level,
        "status": initial_status,
        "is_duress": payload.is_duress,
        "visual_otp_color": otp_color,
        "visual_otp_code": otp_code,
        "nearest_haven": nearest_haven_dict,
        "created_at": created_at,
        "audio_evidence": [],
    }

    db.create_incident(incident_record)

    # Dispatch high-priority FCM wake push in background so response stays <200ms
    try:
        responder_tokens = db.get_responder_fcm_tokens()
        if responder_tokens:
            print(
                f"[ASAP FCM] Queueing emergency push for {incident_id} "
                f"to {len(responder_tokens)} responder token(s)."
            )
            logger.info(
                "Queueing FCM emergency push for %s to %d responder token(s).",
                incident_id,
                len(responder_tokens),
            )
            background_tasks.add_task(
                fcm_service.send_emergency_push,
                responder_tokens,
                incident_record,
            )
        else:
            print(
                f"[ASAP FCM] No responder FCM tokens registered for {incident_id}; push skipped."
            )
            logger.info("No responder FCM tokens registered for %s.", incident_id)
    except Exception as exc:
        logger.warning("Failed to queue FCM push for %s: %s", incident_id, exc)
        print(f"[ASAP FCM] Failed to queue FCM push for {incident_id}: {exc}")

    return SOSTriggerResponse(
        incident_id=incident_id,
        status=initial_status,
        visual_otp_color=otp_color,
        visual_otp_code=otp_code,
        nearest_haven=nearest_haven_obj,
    )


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
):
    if db.get_incident(incident_id) is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )

    audio_bytes = await file.read()
    server_hash = hashlib.sha256(audio_bytes).hexdigest()
    hash_verified = server_hash.lower() == sha256_hash.strip().lower()

    audio_url = db.save_audio_evidence(
        incident_id=incident_id,
        chunk_index=chunk_index,
        audio_bytes=audio_bytes,
        sha256_hash=server_hash,
        hash_verified=hash_verified,
        recorded_at=recorded_at,
    )

    return AudioUploadResponse(
        status="saved",
        incident_id=incident_id,
        chunk_index=chunk_index,
        audio_url=audio_url,
        hash_verified=hash_verified,
    )


@app.post(
    "/api/v1/sos/{incident_id}/cancel",
    response_model=SOSCancelResponse,
    tags=["SOS"],
)
def cancel_sos(incident_id: str, payload: SOSCancelRequest):
    if db.get_incident(incident_id) is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )

    user_info = db.get_user_by_reg_id(payload.user_id)
    real_pin = user_info.get("real_pin") or "1234"
    duress_pin = user_info.get("duress_pin") or "9999"

    if payload.pin == real_pin:
        db.update_incident_status(incident_id, "RESOLVED")
        return SOSCancelResponse(action="STOP_ALL", status="RESOLVED")
    elif payload.pin == duress_pin:
        db.update_incident_status(incident_id, "ACTIVE", is_duress=True)
        return SOSCancelResponse(
            action="FAKE_CANCEL_CONTINUE_SILENTLY", status="ACTIVE"
        )
    else:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Invalid PIN",
        )


@app.get(
    "/api/v1/sos/active",
    response_model=List[IncidentActiveResponse],
    tags=["Security Portal"],
)
def get_active_incidents():
    active_list = db.list_active_incidents()
    return [IncidentActiveResponse(**inc) for inc in active_list]


@app.get(
    "/api/v1/sanctuaries",
    response_model=List[SanctuaryResponse],
    tags=["Security Portal"],
)
def get_sanctuaries():
    sanctuaries_map = db.get_sanctuaries_map()
    return [SanctuaryResponse(**item) for item in sanctuaries_map.values()]


@app.get("/dashboard", include_in_schema=False)
def serve_dashboard():
    if not DASHBOARD_HTML_PATH.exists():
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Dashboard index.html not found",
        )
    return FileResponse(DASHBOARD_HTML_PATH, media_type="text/html")
