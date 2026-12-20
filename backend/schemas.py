from typing import List, Optional
from pydantic import BaseModel, Field


class LoginRequest(BaseModel):
    user_id: str = Field(..., min_length=1)
    password: str = Field(..., min_length=1)


class LoginResponse(BaseModel):
    access_token: str
    role: str
    user_id: str
    campus_id: Optional[str] = None


class NearestHavenResponse(BaseModel):
    id: str
    name: str
    distance_m: float
    latitude: float
    longitude: float


class SOSTriggerRequest(BaseModel):
    user_id: Optional[str] = None
    latitude: float
    longitude: float
    timestamp: Optional[str] = None
    battery_level: Optional[int] = Field(default=None, ge=0, le=100)
    is_duress: bool = False


class SOSTriggerResponse(BaseModel):
    incident_id: str
    status: str
    visual_otp_color: str
    visual_otp_code: str
    nearest_haven: Optional[NearestHavenResponse] = None


class AudioUploadResponse(BaseModel):
    status: str
    incident_id: str
    chunk_index: int
    storage_path: str
    hash_verified: bool


class SOSCancelRequest(BaseModel):
    user_id: Optional[str] = None
    pin: str = Field(..., min_length=1)


class SOSCancelResponse(BaseModel):
    action: str
    status: str


class PinVerifyRequest(BaseModel):
    pin: str = Field(..., min_length=1)


class PinVerifyResponse(BaseModel):
    action: str


class AudioEvidenceItem(BaseModel):
    chunk_index: int
    storage_path: str
    sha256_hash: str
    hash_verified: bool
    recorded_at: str


class AudioSignedChunkResponse(BaseModel):
    chunk_index: int
    storage_path: str
    signed_url: str
    expires_in: int
    sha256_hash: str
    hash_verified: bool
    recorded_at: str


class IncidentActiveResponse(BaseModel):
    incident_id: str
    user_id: str
    user_name: Optional[str] = None
    campus_id: Optional[str] = None
    latitude: float
    longitude: float
    battery_level: Optional[int] = None
    status: str
    is_duress: bool
    visual_otp_color: str
    visual_otp_code: str
    nearest_haven: Optional[NearestHavenResponse] = None
    created_at: str
    audio_evidence: List[AudioEvidenceItem] = []


class SanctuaryResponse(BaseModel):
    id: str
    campus_id: Optional[str] = None
    name: str
    type: str
    latitude: float
    longitude: float
    contact_phone: Optional[str] = None
    is_active: bool = True


class MapTileConfigResponse(BaseModel):
    tile_url: Optional[str] = None
    attribution: str = ""
    maxZoom: int = 19


class CampusConfigResponse(BaseModel):
    campus_id: str
    name: str
    center_lat: float
    center_lon: float
    radius_m: float
    min_radius_m: float
    sanctuaries: List[SanctuaryResponse] = []
    map: MapTileConfigResponse


class FcmTokenRegisterRequest(BaseModel):
    campus_reg_id: Optional[str] = None
    fcm_token: str = Field(..., min_length=1)
    role: Optional[str] = Field(
        default=None, pattern="^(student|guard|admin|sanctuary_hub)$"
    )
    full_name: Optional[str] = None


class FcmTokenRegisterResponse(BaseModel):
    status: str
    campus_reg_id: str
    role: str
