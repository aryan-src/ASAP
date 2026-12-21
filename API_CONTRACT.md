# Project ASAP — API Contract Specification
**Version:** 1.2.0  
**Base URL:** `/api/v1`

---

## Authentication & Authorization

All `/api/v1/...` endpoints except `POST /api/v1/auth/login` require an `Authorization: Bearer <access_token>` header containing an HS256 JWT issued by `/api/v1/auth/login` (valid for `STUDENT_TOKEN_TTL_HOURS`, default `336` hours / 14 days for `student`; `12` hours for `guard` and `admin`).

* Missing, malformed, invalid, or expired tokens return **`401 Unauthorized`**.
* Valid tokens lacking the required role, campus assignment, or resource ownership return **`403 Forbidden`**.
* `campus_id` is embedded in the JWT on login. Changing a user's `campus_id` in the database applies at their next login.
* `student` and `guard` accounts must be assigned a `campus_id` (enforced from the JWT, never from the request body). `admin` accounts are cross-campus (`campus_id: null`) by default.
* `GET /health`, `GET /health/ready`, and `GET /dashboard` remain public.

---

## 0. POST /api/v1/auth/login
Authenticates a seeded user (`student`, `guard`, or `admin`) and issues an HS256 Bearer JWT carrying `sub`, `role`, `campus_id`, `iat`, and `exp` (TTL: `STUDENT_TOKEN_TTL_HOURS`, default `336` hours / 14 days for `student`; `12` hours for `guard` and `admin`).  
Rate-limited to **5 failed attempts per `user_id`** and **100 failed attempts per client IP** (configurable via `LOGIN_IP_LIMIT`) within a 10-minute window (`429 Too Many Requests`).

### Request Body (JSON)
```json
{
  "user_id": "<campus_reg_id>",
  "password": "<user_password>"
}
```

### Response Body (JSON) — Status 200 OK
```json
{
  "access_token": "<jwt>",
  "role": "student",
  "user_id": "<campus_reg_id>",
  "campus_id": "<campus_id>",
  "offline_pin_bundle": "<salted PBKDF2 verifier JSON for student offline PIN cancel (null for non-students)>"
}
```

*(For cross-campus admins, `campus_id` is `null`.)*

### Error Responses
* `401 Unauthorized`: `{"detail": "Invalid credentials"}` (same generic error whether user exists or not)
* `429 Too Many Requests`: `{"detail": "Too many failed login attempts. Please try again later."}`

---

## 0b. POST /api/v1/auth/verify-pin
**Allowed role:** `student` only (`403` for `guard` or `admin`).  
Verifies the student's deactivation/duress PIN in constant time against hashed `real_pin_hash` and `duress_pin_hash` **without mutating any incident** (used when cancelling an offline/queued SOS before it has a `server_incident_id`). Shares a per-student **5 wrong attempts per 10-minute window** rate limiter (`429 Too Many Requests`) with `POST /api/v1/sos/{incident_id}/cancel`. Failed attempts never reveal whether a duress PIN exists or matched.

### Request Body (JSON)
```json
{
  "pin": "<student_pin>"
}
```

### Response Scenarios
* **Real Deactivation PIN (`200 OK`):** `{"action": "STOP_ALL"}`
* **Duress PIN (`200 OK`):** `{"action": "FAKE_CANCEL_CONTINUE_SILENTLY"}`
* **Wrong PIN (`403 Forbidden`):** `{"detail": "Invalid PIN"}`
* **Rate-limited (`429 Too Many Requests`):** `{"detail": "Too many failed PIN attempts. Please try again later."}`

---

## 1. POST /api/v1/sos/trigger
**Allowed role:** `student` only (`403` for `guard`, `admin`, or an unassigned student without `campus_id`).  
Student identity (`sub`) and campus (`campus_id`) come from the JWT. Accepts an optional client-generated `client_sos_id` idempotency key so retries after a dropped/timed-out HTTP response return the existing incident (`200 OK`) instead of creating duplicates; if a real-PIN cancel tombstone already exists for `(sub, client_sos_id)`, returns a resolved response (`200 OK`) without creating an active alert (duress PINs are never tombstoned). Responder FCM token lookup and push dispatch run asynchronously in background tasks. Searches `sanctuaries:<campus_id>` using the campus's `radius_m` and `min_radius_m` config when coordinates are available (skips sanctuary matching when `location_status` is `"unavailable"`), and dispatches FCM push alerts only to `guard`/`sanctuary_hub` responders of that campus. Server authoritatively classifies `location_status` as `"unavailable"` (coordinates omitted or `location_source == "unavailable"`), `"stale"` (`location_source == "last_known"` or `location_age_seconds > 60`), or `"live"`. Coordinates `(0, 0)` (Null Island), partial coordinates, and out-of-range coordinates are rejected with `422 Unprocessable Entity`. If `user_id` is included in the body and does not match the token, the request is rejected with `403 Forbidden`.

### Request Body (JSON)
```json
{
  "client_sos_id": "OFFLINE_1766292544583_412093",
  "latitude": 10.000000,
  "longitude": 10.000000,
  "location_source": "live",
  "location_accuracy_m": 6.5,
  "location_age_seconds": 0,
  "timestamp": "2026-11-25T22:15:00Z",
  "battery_level": 74,
  "is_duress": false
}
```

### Response Body (JSON) — Status 201 Created
```json
{
  "incident_id": "INC_42",
  "status": "ACTIVE",
  "location_status": "live",
  "location_age_seconds": 0,
  "visual_otp_color": "#FFBF00",
  "visual_otp_code": "AMBER FALCON",
  "nearest_haven": {
    "id": "CAMPUS_SANC_01",
    "name": "Library Haven",
    "distance_m": 120.4,
    "latitude": 10.000900,
    "longitude": 10.000600
  }
}
```

---

## 2. POST /api/v1/sos/{incident_id}/audio
**Allowed role:** `student` only (`403` for `guard` or `admin`, or if the incident belongs to another student).  
Uploads rolling 30-second AAC `.m4a` audio chunks with SHA-256 integrity hash.

### Request (`multipart/form-data`)
* `file`: Binary file (`.m4a`, `audio/mp4`)
* `chunk_index`: Integer (`1, 2, 3...`)
* `sha256_hash`: String (64-character hex SHA-256 computed on mobile device)
* `recorded_at`: String (ISO-8601 UTC timestamp)

### Response Body (JSON) — Status 200 OK
```json
{
  "status": "saved",
  "incident_id": "INC_42",
  "chunk_index": 1,
  "storage_path": "INC_42_chunk_1.m4a",
  "hash_verified": true
}
```

---

## 2b. GET /api/v1/sos/{incident_id}/audio
**Allowed roles:** `guard` (own campus incidents only; `403` for another campus), `admin` (all campuses). (`401` unauthenticated, `403` for `student`, `404` if incident not found).  
Lists an incident's audio chunks with short-lived signed URLs (10-minute / 600s TTL) from the private `sos-audio` bucket.

### Response Body (JSON) — Status 200 OK
```json
[
  {
    "chunk_index": 1,
    "storage_path": "INC_42_chunk_1.m4a",
    "signed_url": "https://<project-id>.supabase.co/storage/v1/object/sign/sos-audio/INC_42_chunk_1.m4a?token=...",
    "expires_in": 600,
    "sha256_hash": "a591a6d40bf420404a011733cfb7b190d62c65bf0bcda32b57b277d9ad9f146e",
    "hash_verified": true,
    "recorded_at": "2026-11-25T22:15:30Z"
  }
]
```

---

## 3. POST /api/v1/sos/{incident_id}/cancel and POST /api/v1/sos/cancel-by-client
**Allowed role:** `student` only (`403` for `guard` or `admin`, if the incident belongs to another student, or if a supplied `user_id` mismatches the token).  
Verifies the submitted PIN in constant time against the student's hashed `real_pin_hash` and `duress_pin_hash` provisioned by the seed script — or verifies an incident-bound `offline_proof` HMAC signed with the student's PIN-unwrapped capability key when syncing an offline real-cancel or duress decision on reconnect (never storing plaintext PINs on disk). Shares the per-student **5 wrong attempts per 10-minute window** rate limiter (`429`) with `POST /api/v1/auth/verify-pin`.

`POST /api/v1/sos/cancel-by-client` reconciles queued or unconfirmed SOS alerts by `client_sos_id`:
* If the incident already exists on the server (e.g. lost-response `trigger` timeout), Real PIN resolves it (`RESOLVED`, `"student_cancelled"`) and records a `(student_id, client_sos_id)` tombstone; Duress PIN marks `is_duress = true` and keeps it `ACTIVE`.
* If the server never received the initial trigger, Real PIN records a cancel tombstone (blocking delayed triggers) while Duress PIN **never tombstones** so reconnect delivers the queued alert with `is_duress = true`.

### Request Body (JSON)
```json
{
  "pin": "<student_pin>"
}
```
*(Or `"offline_proof": { "target_id": "...", "action": "...", "nonce": "...", "issued_at": "...", "signature": "..." }` when syncing a locally verified offline decision. `/sos/cancel-by-client` also includes `"client_sos_id": "<local_id>"`.)*

### Response Scenarios
* **Real Deactivation PIN:**
  * Incident status set to `RESOLVED`.
  * Response (`200 OK`): `{"action": "STOP_ALL", "status": "RESOLVED"}`
* **Duress PIN:**
  * Incident remains `ACTIVE` with `is_duress = true`.
  * Response (`200 OK`): `{"action": "FAKE_CANCEL_CONTINUE_SILENTLY", "status": "ACTIVE"}`
* **Wrong PIN:**
  * Response (`403 Forbidden`): `{"detail": "Invalid PIN"}`
* **Rate-limited:**
  * Response (`429 Too Many Requests`): `{"detail": "Too many failed PIN attempts. Please try again later."}`

---

## 4. GET /api/v1/sos/active
**Allowed roles:** `guard` (scoped strictly to the guard's JWT `campus_id`), `admin` (all campuses, with optional `?campus_id=<id>` filter). (`403` for `student`, or if a `guard` requests another `?campus_id=`).  
Polled by Campus Security Web Console.

### Response Body (JSON) — Status 200 OK
```json
[
  {
    "incident_id": "INC_42",
    "user_id": "<student_id>",
    "user_name": "Student Name",
    "campus_id": "<campus_id>",
    "latitude": 10.000000,
    "longitude": 10.000000,
    "location_status": "live",
    "location_source": "live",
    "location_age_seconds": 0,
    "location_accuracy_m": 6.5,
    "battery_level": 74,
    "status": "ACTIVE",
    "lifecycle_state": "triggered",
    "acknowledged_by": null,
    "acknowledged_at": null,
    "responding_by": null,
    "responding_at": null,
    "resolved_by": null,
    "resolved_at": null,
    "resolved_outcome": null,
    "resolved_note": null,
    "is_duress": false,
    "visual_otp_color": "#FFBF00",
    "visual_otp_code": "AMBER FALCON",
    "nearest_haven": {
      "id": "CAMPUS_SANC_01",
      "name": "Library Haven",
      "distance_m": 120.4,
      "latitude": 10.000900,
      "longitude": 10.000600
    },
    "created_at": "2026-11-25T22:15:00Z",
    "audio_evidence": [
      {
        "chunk_index": 1,
        "storage_path": "INC_42_chunk_1.m4a",
        "sha256_hash": "a591a6d40bf420404a011733cfb7b190d62c65bf0bcda32b57b277d9ad9f146e",
        "hash_verified": true,
        "recorded_at": "2026-11-25T22:15:30Z"
      }
    ]
  }
]
```

---

## 5. POST /api/v1/users/fcm-token
**Allowed roles:** `guard` (own `campus_reg_id` only), `admin` (any existing user; `404` if target user does not exist).  
Registering an FCM token clears that same token from any other user row so each device token belongs to at most one user at a time.

### Request Body (JSON)
```json
{
  "campus_reg_id": "<guard_or_user_id>",
  "fcm_token": "<device_fcm_token>"
}
```

### Response Body (JSON) — Status 200 OK
```json
{
  "status": "registered",
  "campus_reg_id": "<guard_or_user_id>",
  "role": "guard"
}
```

---

## 5b. DELETE /api/v1/users/fcm-token
**Allowed roles:** `guard` (own `campus_reg_id` only; omitting `?campus_reg_id=` clears the authenticated user's token), `admin` (own or `?campus_reg_id=<user_id>` for any existing user; `404` if target user does not exist).  
Clears the stored `fcm_token` (`NULL` in database) on logout so that former devices immediately stop receiving emergency alerts. Idempotent if already cleared.

### Response Body (JSON) — Status 200 OK
```json
{
  "status": "unregistered",
  "campus_reg_id": "<guard_or_user_id>",
  "role": "guard"
}
```

---

## 6. GET /api/v1/sanctuaries
**Allowed roles:** `student`, `guard` (returns sanctuaries for JWT `campus_id`; `403` on mismatched `?campus_id=`), `admin` (returns all active sanctuaries, or filtered by `?campus_id=<id>`).  
Returns active verified Safe Havens.

---

## 7. GET /api/v1/campus/config
**Allowed roles:** `student`, `guard` (returns JWT `campus_id` config; `403` on unassigned account or mismatched `?campus_id=`), `admin` (accepts optional `?campus_id=<id>`, or returns the admin's `campus_id` / first active campus).  
Returns campus map center, perimeter radius, `min_radius_m` (`0.0` while donut geofence is disabled), active sanctuaries for that campus, and the resolved Web Console `map` tile config (`tile_url` resolved from `MAP_TILE_URL` + `MAP_TILE_KEY`, `attribution` from `MAP_TILE_ATTRIBUTION`, and `maxZoom` from `MAP_TILE_MAX_ZOOM` default `19`). `tile_url` is `null` if `MAP_TILE_URL` is unset or expects a missing `MAP_TILE_KEY` (never defaults to `tile.openstreetmap.org`). Returns `404 Not Found` if no campus has been seeded yet.

### Response Body (JSON) — Status 200 OK
```json
{
  "campus_id": "<campus_id>",
  "name": "Campus Name",
  "center_lat": 10.000000,
  "center_lon": 10.000000,
  "radius_m": 500.0,
  "min_radius_m": 0.0,
  "sanctuaries": [
    {
      "id": "CAMPUS_SANC_01",
      "campus_id": "<campus_id>",
      "name": "Library Haven",
      "type": "study_hub",
      "latitude": 10.000900,
      "longitude": 10.000600,
      "contact_phone": "+000000000001",
      "is_active": true
    }
  ],
  "map": {
    "tile_url": "https://tiles.example.com/styles/dark/{z}/{x}/{y}.png?key=<resolved_key>",
    "attribution": "© Tile Provider © OpenStreetMap contributors",
    "maxZoom": 19
  }
}
```

---

## 8. GET /health and GET /health/ready
Public liveness and readiness endpoints (no authentication required):

* `GET /health` — Zero-dependency liveness probe (never calls Supabase or Redis). Used for Render's `healthCheckPath` and external keep-warm pingers. Returns `200 OK`:
  ```json
  {"status": "ASAP backend alive"}
  ```
* `GET /health/ready` — Dependency readiness probe cached for **10 seconds**, returning coarse status only (no stack traces, URLs, or credentials). Returns `200 OK` when ready (`database: ok` and `redis: ok | fallback`) or `503 Service Unavailable` when degraded:
  ```json
  {
    "status": "ready",
    "checks": {
      "database": "ok",
      "redis": "ok"
    }
  }
  ```

---

## 9. Incident Lifecycle Endpoints (`guard` of incident's campus, `admin` any campus)

State progression (strict order, no skipping or backwards transitions, immutable once `resolved`):
`triggered` -> `acknowledged` -> `responding` -> `resolved`

Students (`403`) never call lifecycle endpoints and never receive lifecycle state in `trigger`, `audio`, or `cancel` responses.

### 9a. `POST /api/v1/sos/{incident_id}/acknowledge`
First-guard-wins atomic transition from `triggered` to `acknowledged`. Sets `acknowledged_by` and `acknowledged_at` and pushes `ASAP_INCIDENT_UPDATE` to campus responders.
* **200 OK:**
  ```json
  {
    "incident_id": "INC_42",
    "status": "ACTIVE",
    "lifecycle_state": "acknowledged",
    "actor_id": "GRD_01",
    "is_original_handler": true,
    "acknowledged_by": "GRD_01",
    "acknowledged_at": "2026-12-20T12:00:00Z",
    "responding_by": null,
    "responding_at": null,
    "resolved_by": null,
    "resolved_at": null,
    "resolved_outcome": null,
    "resolved_note": null
  }
  ```
* **409 Conflict** variants (`conflict_reason`):
  * `"already_acknowledged"` — `{"detail": "Already acknowledged by GRD_01", "conflict_reason": "already_acknowledged", "lifecycle_state": "acknowledged", "acknowledged_by": "GRD_01"}`
  * `"student_cancelled"` — `{"detail": "Cancelled by student", "conflict_reason": "student_cancelled", "lifecycle_state": "resolved", "resolved_outcome": "student_cancelled", "resolved_by": "STU_101"}`
  * `"already_resolved"` — `{"detail": "Incident already resolved (handled)", "conflict_reason": "already_resolved", "lifecycle_state": "resolved", "resolved_outcome": "handled", "resolved_by": "GRD_01"}`

### 9b. `POST /api/v1/sos/{incident_id}/en-route`
Transitions `acknowledged` -> `responding`. Any `guard` of the incident's campus or `admin` may call this (`is_original_handler` indicates whether caller matches `acknowledged_by`). Records `actor_id` in `incident_events` and pushes `ASAP_INCIDENT_UPDATE`.

### 9c. `POST /api/v1/sos/{incident_id}/resolve`
Transitions `responding` -> `resolved` (`status` becomes `"RESOLVED"`). Any `guard` of the incident's campus or `admin` may call this. Records `actor_id` in `incident_events` and pushes `ASAP_INCIDENT_UPDATE`.
```json
{
  "outcome": "handled",
  "note": "Student safe at Guard Post 2"
}
```
Required `outcome`: `"handled" | "false_alarm" | "referred_112" | "other"`. (`"student_cancelled"` is server-only for real-PIN student cancellation.)

---

## 10. Data-Only FCM Push Types (No Raw Coordinates)
All campus responder pushes remain high-priority **data-only** FCM messages and **never** contain `latitude` or `longitude`:
* **`ASAP_SOS`**: `type`, `incident_id`, `student_id`, `visual_otp_code`, `visual_otp_color`, `nearest_haven_name`, `distance_m`, `location_status`, `location_age_seconds`, `location_summary`, `is_duress`.
* **`ASAP_INCIDENT_UPDATE`**: `type`, `incident_id`, `student_id`, `lifecycle_state`, `acknowledged_by`, `actor_id`, `resolved_outcome`, `timestamp`.
* **`ASAP_SOS_CANCELLED`** (real-PIN cancel only, never duress): `type`, `incident_id`, `student_id`, `lifecycle_state` (`"resolved"`), `resolved_outcome` (`"student_cancelled"`), `timestamp`.
