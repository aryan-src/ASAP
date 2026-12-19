# Project ASAP — API Contract Specification
**Version:** 1.1.0  
**Base URL:** `/api/v1`

---

## Authentication & Authorization

All `/api/v1/...` endpoints except `POST /api/v1/auth/login` require an `Authorization: Bearer <access_token>` header containing an HS256 JWT issued by `/api/v1/auth/login` (valid for 12 hours).

* Missing, malformed, invalid, or expired tokens return **`401 Unauthorized`**.
* Valid tokens lacking the required role or resource ownership return **`403 Forbidden`**.
* `GET /health` and `GET /dashboard` remain public.

---

## 0. POST /api/v1/auth/login
Authenticates a seeded user (`student`, `guard`, or `admin`) and issues a 12-hour HS256 Bearer JWT.  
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
  "user_id": "<campus_reg_id>"
}
```

### Error Responses
* `401 Unauthorized`: `{"detail": "Invalid credentials"}` (same generic error whether user exists or not)
* `429 Too Many Requests`: `{"detail": "Too many failed login attempts. Please try again later."}`

---

## 1. POST /api/v1/sos/trigger
**Allowed role:** `student` only (`403` for `guard` or `admin`).  
Student identity comes from the JWT `sub` claim. If `user_id` is included in the body and does not match the token, the request is rejected with `403 Forbidden`.

### Request Body (JSON)
```json
{
  "latitude": 26.846723,
  "longitude": 80.946211,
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
  "visual_otp_color": "#FFBF00",
  "visual_otp_code": "AMBER FALCON",
  "nearest_haven": {
    "id": "SANC_01",
    "name": "24/7 Library Desk",
    "distance_m": 120.4,
    "latitude": 26.847500,
    "longitude": 80.946800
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
**Allowed roles:** `guard`, `admin` (`401` unauthenticated, `403` for `student`, `404` if incident not found).  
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

## 3. POST /api/v1/sos/{incident_id}/cancel
**Allowed role:** `student` only (`403` for `guard` or `admin`, if the incident belongs to another student, or if a supplied `user_id` mismatches the token).  
Verifies the submitted PIN in constant time against the student's hashed `real_pin_hash` and `duress_pin_hash` provisioned by the seed script.

### Request Body (JSON)
```json
{
  "pin": "<student_pin>"
}
```

### Response Scenarios
* **Real Deactivation PIN:**
  * Incident status set to `RESOLVED`.
  * Response (`200 OK`): `{"action": "STOP_ALL", "status": "RESOLVED"}`
* **Duress PIN:**
  * Incident remains `ACTIVE` with `is_duress = true`.
  * Response (`200 OK`): `{"action": "FAKE_CANCEL_CONTINUE_SILENTLY", "status": "ACTIVE"}`
* **Wrong PIN:**
  * Response (`403 Forbidden`): `{"detail": "Invalid PIN"}`

---

## 4. GET /api/v1/sos/active
**Allowed roles:** `guard`, `admin` (`403` for `student`).  
Polled by Campus Security Web Console.

### Response Body (JSON) — Status 200 OK
```json
[
  {
    "incident_id": "INC_42",
    "user_id": "<student_id>",
    "user_name": "Student Name",
    "latitude": 26.846723,
    "longitude": 80.946211,
    "battery_level": 74,
    "status": "ACTIVE",
    "is_duress": false,
    "visual_otp_color": "#FFBF00",
    "visual_otp_code": "AMBER FALCON",
    "nearest_haven": {
      "id": "SANC_01",
      "name": "24/7 Library Desk",
      "distance_m": 120.4,
      "latitude": 26.847500,
      "longitude": 80.946800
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

## 6. GET /api/v1/sanctuaries
**Allowed roles:** `student`, `guard`, `admin` (any authenticated role).  
Returns active verified Safe Havens.
