import math
from typing import List, Literal, Optional
from pydantic import BaseModel, Field, model_validator

LocationSource = Literal["live", "last_known", "unavailable"]
LifecycleState = Literal["triggered", "acknowledged", "responding", "resolved"]
ResolveOutcomeInput = Literal["handled", "false_alarm", "referred_112", "other"]
ResolveOutcomeStored = Literal[
    "handled",
    "false_alarm",
    "referred_112",
    "other",
    "student_cancelled",
    "admin_closed",
]
ResolveRequestStatus = Literal[
    "none",
    "pending",
    "confirmed",
    "rejected",
    "timed_out",
]
NeedsAdminReviewReason = Literal[
    "rejected_by_student",
    "timeout",
    "unacknowledged_timeout",
    "late_offline_duress",
]
ResolveDecision = Literal["confirm", "reject"]


class LoginRequest(BaseModel):
    user_id: str = Field(..., min_length=1)
    password: str = Field(..., min_length=1)


class LoginResponse(BaseModel):
    access_token: str
    role: str
    user_id: str
    campus_id: Optional[str] = None
    offline_pin_bundle: Optional[str] = None


class NearestHavenResponse(BaseModel):
    id: str
    name: str
    distance_m: float
    latitude: float
    longitude: float


class SOSTriggerRequest(BaseModel):
    user_id: Optional[str] = None
    client_sos_id: Optional[str] = Field(default=None, min_length=4, max_length=128)
    latitude: Optional[float] = Field(default=None, ge=-90.0, le=90.0)
    longitude: Optional[float] = Field(default=None, ge=-180.0, le=180.0)
    location_source: Optional[LocationSource] = None
    location_accuracy_m: Optional[float] = Field(default=None, ge=0.0, le=50000.0)
    location_age_seconds: Optional[int] = Field(default=None, ge=0, le=2592000)
    timestamp: Optional[str] = None
    battery_level: Optional[int] = Field(default=None, ge=0, le=100)
    is_duress: bool = False

    @model_validator(mode="after")
    def validate_location_fields(self) -> "SOSTriggerRequest":
        if (self.latitude is None) != (self.longitude is None):
            raise ValueError(
                "latitude and longitude must both be provided or both omitted"
            )
        if self.latitude is not None and self.longitude is not None:
            if not (math.isfinite(self.latitude) and math.isfinite(self.longitude)):
                raise ValueError("latitude and longitude must be finite numbers")
            if self.latitude == 0.0 and self.longitude == 0.0:
                raise ValueError("Null Island (0, 0) is not a valid SOS coordinate")
        if self.location_accuracy_m is not None and not math.isfinite(self.location_accuracy_m):
            raise ValueError("location_accuracy_m must be finite")
        if self.location_source == "unavailable" and (
            self.latitude is not None or self.longitude is not None
        ):
            raise ValueError(
                "latitude and longitude must be null when location_source is unavailable"
            )
        if self.location_source in ("live", "last_known") and (
            self.latitude is None or self.longitude is None
        ):
            raise ValueError(
                "latitude and longitude are required when location_source is live or last_known"
            )
        return self


class SOSTriggerResponse(BaseModel):
    incident_id: str
    status: str
    visual_otp_color: str
    visual_otp_code: str
    nearest_haven: Optional[NearestHavenResponse] = None
    location_status: str = "live"
    location_age_seconds: Optional[int] = None


class AudioUploadResponse(BaseModel):
    status: str
    incident_id: str
    chunk_index: int
    storage_path: str
    hash_verified: bool
    incident_closed: bool = False


class OfflineProofPayload(BaseModel):
    target_id: str = Field(..., min_length=1, max_length=128)
    action: Literal["STOP_ALL", "FAKE_CANCEL_CONTINUE_SILENTLY"]
    nonce: str = Field(..., min_length=8, max_length=128)
    issued_at: str = Field(..., min_length=1, max_length=64)
    signature: str = Field(..., min_length=32, max_length=128)


class SOSCancelRequest(BaseModel):
    user_id: Optional[str] = None
    pin: Optional[str] = Field(default=None, min_length=1)
    offline_proof: Optional[OfflineProofPayload] = None

    @model_validator(mode="after")
    def validate_pin_or_proof(self) -> "SOSCancelRequest":
        if self.pin is None and self.offline_proof is None:
            raise ValueError("Either pin or offline_proof must be provided")
        return self


class SOSCancelResponse(BaseModel):
    action: str
    status: str


class SOSCancelByClientRequest(BaseModel):
    client_sos_id: str = Field(..., min_length=4, max_length=128)
    pin: Optional[str] = Field(default=None, min_length=1)
    offline_proof: Optional[OfflineProofPayload] = None

    @model_validator(mode="after")
    def validate_pin_or_proof(self) -> "SOSCancelByClientRequest":
        if self.pin is None and self.offline_proof is None:
            raise ValueError("Either pin or offline_proof must be provided")
        return self


class SOSCancelByClientResponse(BaseModel):
    action: str
    status: str
    incident_id: Optional[str] = None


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


class ResolveIncidentRequest(BaseModel):
    outcome: ResolveOutcomeInput
    note: Optional[str] = Field(default=None, max_length=500)


class ResolveRequestRespondRequest(BaseModel):
    decision: ResolveDecision
    pin: Optional[str] = Field(default=None, min_length=1)
    offline_proof: Optional[OfflineProofPayload] = None

    @model_validator(mode="after")
    def validate_confirm_credentials(self) -> "ResolveRequestRespondRequest":
        if self.decision == "confirm" and self.pin is None and self.offline_proof is None:
            raise ValueError("Either pin or offline_proof is required when decision is confirm")
        return self


class ResolveRequestRespondResponse(BaseModel):
    decision: ResolveDecision
    action: str
    status: str
    incident_id: str


class AdminCloseIncidentRequest(BaseModel):
    reason: str = Field(..., min_length=3, max_length=1000)
    outcome: Optional[ResolveOutcomeInput] = None

    @model_validator(mode="after")
    def validate_non_blank_reason(self) -> "AdminCloseIncidentRequest":
        if len(self.reason.strip()) < 3:
            raise ValueError("reason must contain at least 3 non-whitespace characters")
        return self


class StudentResolveRequestView(BaseModel):
    status: ResolveRequestStatus = "none"
    requested_at: Optional[str] = None
    expires_at: Optional[str] = None
    remaining_seconds: Optional[int] = None


class StudentMyActiveSosResponse(BaseModel):
    has_active_incident: bool
    explicitly_closed: bool = False
    closed_incident_id: Optional[str] = None
    incident_id: Optional[str] = None
    client_sos_id: Optional[str] = None
    status: Optional[str] = None
    lifecycle_state: Optional[LifecycleState] = None
    acknowledged_at: Optional[str] = None
    responding_at: Optional[str] = None
    visual_otp_color: Optional[str] = None
    visual_otp_code: Optional[str] = None
    nearest_haven: Optional[NearestHavenResponse] = None
    created_at: Optional[str] = None
    resolve_request: Optional[StudentResolveRequestView] = None


class IncidentTransitionResponse(BaseModel):
    incident_id: str
    status: str
    lifecycle_state: LifecycleState
    actor_id: str
    is_original_handler: bool
    acknowledged_by: Optional[str] = None
    acknowledged_at: Optional[str] = None
    responding_by: Optional[str] = None
    responding_at: Optional[str] = None
    resolved_by: Optional[str] = None
    resolved_at: Optional[str] = None
    resolved_outcome: Optional[ResolveOutcomeStored] = None
    resolved_note: Optional[str] = None
    resolve_request_status: ResolveRequestStatus = "none"
    resolve_requested_by: Optional[str] = None
    resolve_requested_at: Optional[str] = None
    resolve_request_expires_at: Optional[str] = None
    resolve_requested_outcome: Optional[ResolveOutcomeInput] = None
    resolve_requested_note: Optional[str] = None
    resolve_responded_at: Optional[str] = None
    needs_admin_review: bool = False
    needs_admin_review_reason: Optional[NeedsAdminReviewReason] = None
    needs_admin_review_at: Optional[str] = None
    admin_closed_by: Optional[str] = None
    admin_closed_at: Optional[str] = None
    admin_close_reason: Optional[str] = None


class IncidentActiveResponse(BaseModel):
    incident_id: str
    user_id: str
    user_name: Optional[str] = None
    campus_id: Optional[str] = None
    latitude: Optional[float] = None
    longitude: Optional[float] = None
    location_status: str = "live"
    location_source: Optional[str] = None
    location_age_seconds: Optional[int] = None
    location_accuracy_m: Optional[float] = None
    battery_level: Optional[int] = None
    status: str
    lifecycle_state: LifecycleState = "triggered"
    acknowledged_by: Optional[str] = None
    acknowledged_at: Optional[str] = None
    responding_by: Optional[str] = None
    responding_at: Optional[str] = None
    resolved_by: Optional[str] = None
    resolved_at: Optional[str] = None
    resolved_outcome: Optional[ResolveOutcomeStored] = None
    resolved_note: Optional[str] = None
    resolve_request_status: ResolveRequestStatus = "none"
    resolve_requested_by: Optional[str] = None
    resolve_requested_at: Optional[str] = None
    resolve_request_expires_at: Optional[str] = None
    resolve_requested_outcome: Optional[ResolveOutcomeInput] = None
    resolve_requested_note: Optional[str] = None
    resolve_responded_at: Optional[str] = None
    needs_admin_review: bool = False
    needs_admin_review_reason: Optional[NeedsAdminReviewReason] = None
    needs_admin_review_at: Optional[str] = None
    admin_closed_by: Optional[str] = None
    admin_closed_at: Optional[str] = None
    admin_close_reason: Optional[str] = None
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
