import hashlib
import random
from datetime import datetime, timezone
from typing import Dict, List, Optional
import uuid

from fastapi import FastAPI, File, Form, HTTPException, UploadFile, status
from fastapi.middleware.cors import CORSMiddleware

from backend.geo_math import find_nearby_sanctuaries
from backend.schemas import (
    AudioUploadResponse,
    IncidentActiveResponse,
    NearestHavenResponse,
    SOSCancelRequest,
    SOSCancelResponse,
    SOSTriggerRequest,
    SOSTriggerResponse,
)

app = FastAPI(
    title="ASAP Campus SOS API",
    description="Campus Safety and Emergency Response Backend",
    version="1.0.0",
)

# Enable CORS so local web dashboards and mobile clients can communicate
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

# In-memory storage for Phase 1 Step 3 local testing
incidents_db: Dict[str, dict] = {}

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

# Mock student profiles for demo/testing
MOCK_USERS = {
    "STU_101": {"full_name": "Student A", "real_pin": "1234", "duress_pin": "9999"},
    "STU_102": {"full_name": "Student B", "real_pin": "1234", "duress_pin": "9999"},
}


def generate_visual_otp():
    color = random.choice(OTP_COLORS)
    code = f"{random.choice(OTP_ADJECTIVES)} {random.choice(OTP_NOUNS)}"
    return color, code


@app.get("/health", tags=["System"])
def health_check():
    return {"status": "ASAP backend alive"}


@app.post(
    "/api/v1/sos/trigger",
    response_model=SOSTriggerResponse,
    status_code=status.HTTP_201_CREATED,
    tags=["SOS"],
)
def trigger_sos(payload: SOSTriggerRequest):
    # Incident ID generation
    incident_id = f"INC_{uuid.uuid4().hex[:8].upper()}"

    # Query nearest safe haven (stationary havens use min_radius_m=0)
    nearby_havens = find_nearby_sanctuaries(
        lat=payload.latitude,
        lon=payload.longitude,
        max_radius_m=500.0,
        min_radius_m=0.0,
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

    user_info = MOCK_USERS.get(payload.user_id, {"full_name": "Campus Student"})

    incident_record = {
        "incident_id": incident_id,
        "user_id": payload.user_id,
        "user_name": user_info.get("full_name"),
        "latitude": payload.latitude,
        "longitude": payload.longitude,
        "battery_level": payload.battery_level,
        "status": "ACTIVE",
        "is_duress": payload.is_duress,
        "visual_otp_color": otp_color,
        "visual_otp_code": otp_code,
        "nearest_haven": nearest_haven_dict,
        "created_at": created_at,
        "audio_evidence": [],
    }

    incidents_db[incident_id] = incident_record

    return SOSTriggerResponse(
        incident_id=incident_id,
        status="ACTIVE",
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
    if incident_id not in incidents_db:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )

    audio_bytes = await file.read()
    server_hash = hashlib.sha256(audio_bytes).hexdigest()
    hash_verified = server_hash.lower() == sha256_hash.strip().lower()

    # In local testing, construct mock storage URL (wired to Supabase in Step 4)
    audio_url = f"https://mock-storage.supabase.co/storage/v1/object/public/sos-audio/{incident_id}_chunk_{chunk_index}.m4a"

    evidence_item = {
        "chunk_index": chunk_index,
        "audio_url": audio_url,
        "sha256_hash": server_hash,
        "hash_verified": hash_verified,
        "recorded_at": recorded_at,
    }

    incidents_db[incident_id]["audio_evidence"].append(evidence_item)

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
    if incident_id not in incidents_db:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Incident {incident_id} not found",
        )

    incident = incidents_db[incident_id]
    user_info = MOCK_USERS.get(
        payload.user_id, {"real_pin": "1234", "duress_pin": "9999"}
    )
    real_pin = user_info.get("real_pin", "1234")
    duress_pin = user_info.get("duress_pin", "9999")

    if payload.pin == real_pin:
        incident["status"] = "CANCELLED"
        return SOSCancelResponse(action="STOP_ALL", status="CANCELLED")
    elif payload.pin == duress_pin:
        incident["status"] = "DURESS_ACTIVE"
        incident["is_duress"] = True
        return SOSCancelResponse(
            action="FAKE_CANCEL_CONTINUE_SILENTLY", status="DURESS_ACTIVE"
        )
    else:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid PIN",
        )


@app.get(
    "/api/v1/sos/active",
    response_model=List[IncidentActiveResponse],
    tags=["Security Portal"],
)
def get_active_incidents():
    active_list = [
        IncidentActiveResponse(**inc)
        for inc in incidents_db.values()
        if inc["status"] in ("ACTIVE", "DURESS_ACTIVE")
    ]
    return active_list
