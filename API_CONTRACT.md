# Project ASAP — API Contract Specification
**Version:** 1.0.0 (75-Day Solo MVP)  
**Base URL:** `/api/v1`

---

## 1. POST /api/v1/sos/trigger
Triggered by student or user upon completion of the 5-second countdown.

### Request Body (JSON)
```json
{
  "user_id": "STU_101",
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
  "audio_url": "https://<project-id>.supabase.co/storage/v1/object/public/sos-audio/INC_42_chunk_1.m4a",
  "hash_verified": true
}
```

---

## 3. POST /api/v1/sos/{incident_id}/cancel
Called when a PIN is entered on the SOS abort/cancel screen.

### Request Body (JSON)
```json
{
  "user_id": "STU_101",
  "pin": "9999"
}
```

### Response Scenarios
* **Real PIN (`1234`):**
  * Incident status set to `RESOLVED`.
  * Response (`200 OK`): `{"action": "STOP_ALL", "status": "RESOLVED"}`
* **Duress PIN (`9999`):**
  * Incident remains `ACTIVE` with `is_duress = true`.
  * Response (`200 OK`): `{"action": "FAKE_CANCEL_CONTINUE_SILENTLY", "status": "ACTIVE"}`
* **Wrong PIN:**
  * Response (`403 Forbidden`): `{"detail": "Invalid PIN"}`

---

## 4. GET /api/v1/sos/active
Polled by Campus Security Web Dashboard every 3 seconds.

### Response Body (JSON) — Status 200 OK
```json
[
  {
    "incident_id": "INC_42",
    "user_id": "STU_101",
    "user_name": "Student A",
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
        "audio_url": "https://<project-id>.supabase.co/storage/v1/object/public/sos-audio/INC_42_chunk_1.m4a",
        "sha256_hash": "a591a6d40bf420404a011733cfb7b190d62c65bf0bcda32b57b277d9ad9f146e",
        "hash_verified": true,
        "recorded_at": "2026-11-25T22:15:30Z"
      }
    ]
  }
]
```
