# Project ASAP — Deep-Dive Study Brief

> **How to use this brief:** Every claim below comes directly from reading the source files, configuration files, and running the automated test suites in this repository. Items reasoned from behavior rather than directly observed in a live run are marked `(inferred)`, and items that could not be verified directly in this workspace are marked `(unverified)`. Technical terms are defined in plain language the first time they appear, with a full **Glossary** in Section 13.

---

## 1. One-Paragraph Summary

**Project ASAP (Alert System for Assistance and Protection)** is an Android-first campus emergency system built around getting a person in danger to the closest manned campus building rather than waiting for outside police (`README.md:3`; `PROJECT_PLAN.md:9`). Three types of people interact with the system: **(1) the Student** (`STU_101`), who taps `TRIGGER SOS` in the Flutter mobile app (`mobile_app/lib/main.dart:53, 1247-1284`), gets guided to the nearest verified **Safe Haven** within 500 meters, and secretly records 30-second audio clips; **(2) the Security Guard / Responder** (`GRD_01`), who either watches the live browser-based **Guard Dashboard** (`dashboard/index.html`) or switches the same Android app into `"Guard / Haven Mode"` (`mobile_app/lib/main.dart:23, 734`) to receive a loud lock-screen alarm via **Firebase Cloud Messaging (FCM)** and verify the student from 10 meters away using a matching **Visual OTP** color-and-word code; and **(3) Safe Haven hubs** (6 seeded campus posts such as the 24/7 Library Desk and Hostel Security Gates in `backend/schema.sql:65-72`), which are stored in the database and listed as routing targets, though no live hub-specific phone registration UI exists yet in the mobile app (`mobile_app/lib/main.dart:217-218`). Working today: the FastAPI backend (`backend/main.py`) deployed on Render (`https://asap-campus-sos.onrender.com`, verified live with `GET /health` returning HTTP `200`), live **Supabase** PostgreSQL + public `sos-audio` storage bucket, live **Upstash Redis GEO** spatial index, initialized **Firebase Admin SDK** push credentials, the dark-mode **Leaflet** Guard Dashboard polling every 3 seconds, the Flutter + Kotlin Android app (countdown, slide-to-cancel, GPS snapshot, 500 m Safe Haven matching, Visual OTP full-screen beacon, Duress PIN `9999` stealth mode, rolling 30-second SHA-256 audio uploads, SQLite offline queue + SMS composer, and native Android lock-screen `STREAM_ALARM` wakeup), and **30 passing automated tests** (21 backend mock tests + 9 Flutter unit/widget tests).

---

## 2. File Map

| Path | Layer | Role in One Line |
| :--- | :--- | :--- |
| `backend/main.py` | Backend (Python) | Runs the FastAPI server (`lifespan`, CORS middleware, 6 `/api/v1/...` routes, `/health`, and `/dashboard` static HTML serving). |
| `backend/schemas.py` | Backend (Python) | Defines Pydantic request and response shapes (data validation models) for triggers, audio uploads, PIN cancels, sanctuaries, and FCM tokens. |
| `backend/db.py` | Backend (Python) | Talks to Supabase PostgreSQL and `sos-audio` Storage, with an in-memory fallback (`local_incidents_db`) when cloud keys are absent or mock mode is on. |
| `backend/redis_geo.py` | Backend (Python) | Connects to Upstash Redis over TLS (`rediss://`), seeds sanctuary coordinates, and runs `GEOSEARCH` within 500 m with automatic Haversine fallback. |
| `backend/geo_math.py` | Backend (Python) | Computes straight-line Earth surface distance (`haversine_meters`) and holds the fallback list of 6 `STANDARD_SANCTUARIES`. |
| `backend/fcm_service.py` | Backend (Python) | Loads Firebase service-account credentials and sends high-priority Android data-only FCM wake pushes (`send_emergency_push`). |
| `backend/env_loader.py` | Backend (Python) | Loads environment variables from `backend/.env` (or `backend/.env.txt`) unless `ASAP_USE_LOCAL_MOCK=1` is set. |
| `backend/schema.sql` | Backend (SQL) | Creates the 4 Supabase PostgreSQL tables (`users`, `sanctuaries`, `incidents`, `audio_evidence`), indexes, and seed rows (`STU_101` and `SANC_01`–`SANC_06`). |
| `backend/requirements.txt` | Backend (Config) | Lists the 10 Python packages (`fastapi`, `uvicorn`, `redis`, `supabase`, `firebase-admin`, `pytest`, etc.). |
| `backend/tests/test_api.py` | Backend (Tests) | 12 `pytest` tests checking `/health`, SOS trigger, SHA-256 verification, Real/Duress PINs, sanctuaries, dashboard HTML, and mocked FCM dispatch. |
| `backend/tests/test_geo_math.py` | Backend (Tests) | 4 `pytest` tests verifying Haversine accuracy, 500 m inclusion/exclusion, and the 15 m donut geofence filter. |
| `backend/tests/test_redis_geo.py` | Backend (Tests) | 5 `pytest` tests verifying Redis `(lon, lat)` argument order, `GEOSEARCH` parsing, Haversine fallback, and invalid URL rejection. |
| `dashboard/index.html` | Guard Portal (HTML/JS) | Single-file web console using Tailwind CSS and Leaflet.js that polls `/api/v1/sos/active` every 3 seconds and plays `.m4a` clips. |
| `mobile_app/lib/main.dart` | Mobile UI (Dart) | Main Flutter screen for Student Mode, Guard / Haven Mode, 5s countdown, Active SOS, Full-Screen Visual OTP, and Deactivate PIN dialog. |
| `mobile_app/lib/services/api_service.dart` | Mobile Network (Dart) | Sends HTTP requests (`checkHealth`, `triggerSos`, `uploadAudioChunk`, `cancelSos`, `registerFcmToken`, `fetchSanctuaries`). |
| `mobile_app/lib/services/location_service.dart` | Mobile GPS (Dart) | Requests Android location permission and fetches one high-accuracy GPS fix (with 10s timeout and last-known-position fallback). |
| `mobile_app/lib/services/audio_evidence_service.dart` | Mobile Audio (Dart) | Records rolling 30s `.m4a` chunks, hashes bytes with SHA-256, uploads them, or queues them offline on failure. |
| `mobile_app/lib/services/offline_queue_service.dart` | Mobile Storage (Dart) | Manages local SQLite database `asap_offline.db` and flushes queued SOS alerts and audio clips when connectivity returns. |
| `mobile_app/lib/services/local_geo_math.dart` | Mobile Geo/SMS (Dart) | Runs offline Haversine Safe Haven lookup against cached/seed havens and builds `sms:<phone>?body=...` links. |
| `mobile_app/lib/services/fcm_client_service.dart` | Mobile Push (Dart) | Initializes Firebase on Android, registers the device's FCM/FID token with the backend, and listens for foreground FCM messages. |
| `mobile_app/lib/services/emergency_platform_service.dart` | Mobile Bridge (Dart) | Talks to Kotlin over a `MethodChannel` (`com.asap.mobile_app/emergency`) to start the foreground service and trigger/silence alarms. |
| `mobile_app/test/widget_test.dart` | Mobile (Tests) | 9 Flutter unit and widget tests covering countdown/cancel, JSON parsing, Visual OTP UI, Guard Mode toggle, Haversine, and SQLite queue flushing. |
| `mobile_app/android/app/src/main/AndroidManifest.xml` | Android Config (XML) | Declares permissions (GPS, mic, foreground service, wake lock, full-screen intent, cleartext HTTP) and registers Kotlin components. |
| `mobile_app/android/app/build.gradle.kts` | Android Build (Gradle) | Sets app ID `com.asap.mobile_app`, includes Google Services plugin and Firebase Messaging BOM, and configures debug/release builds. |
| `mobile_app/android/app/src/main/kotlin/com/asap/mobile_app/MainActivity.kt` | Android Bridge (Kotlin) | Hosts the Flutter UI, applies lock-screen window flags (`setShowWhenLocked`, `setTurnScreenOn`), and handles `MethodChannel` calls. |
| `mobile_app/android/app/src/main/kotlin/com/asap/mobile_app/AsapForegroundService.kt` | Android Service (Kotlin) | Keeps the app alive in background with a silent notification (`"ASAP Campus Service — Active"`) and a 4-hour `PARTIAL_WAKE_LOCK`. |
| `mobile_app/android/app/src/main/kotlin/com/asap/mobile_app/AsapFirebaseMessagingService.kt` | Android Push (Kotlin) | Intercepts incoming `ASAP_SOS` FCM data messages even when the app is closed and immediately fires `AsapAlarmHelper.triggerEmergencyAlert`. |
| `mobile_app/android/app/src/main/kotlin/com/asap/mobile_app/AsapAlarmHelper.kt` | Android Alarm (Kotlin) | Acquires a 10s bright screen wake lock, loops `STREAM_ALARM` sound, and shows a high-priority full-screen lock-screen notification. |
| `render.yaml` & `Procfile` | Deployment (Config) | Configures Render.com free-tier Python deployment running `uvicorn backend.main:app --host 0.0.0.0 --port $PORT`. |
| `API_CONTRACT.md` & `README.md` | Documentation | Documents REST request/response shapes, setup instructions, environment variables, and demo steps. |
| `PROJECT_PLAN.md` | Blueprint (Docs) | Early master architecture plan ("Project SAFE") describing aspirational features (BLE fob, WebSockets, 112 webhook) not all built in the MVP. |
| `backend/.env`, `backend/firebase-service-account.json`, `mobile_app/android/app/google-services.json` | Secrets / App Config | Git-ignored local secret and Firebase config files present on disk (actual key/token values intentionally omitted). |

---

## 3. The First 60 Seconds of an SOS (Step by Step)

> **Definitions used here:**
> - **Haptic feedback**: Short phone vibrations used instead of sound — *Example: a silent buzz once per second during a countdown.*
> - **API endpoint**: A specific web URL on the backend server that accepts a request and sends back structured data — *Example: sending GPS coordinates to `/api/v1/sos/trigger`.*
> - **JSON (JavaScript Object Notation)**: Plain-text key-value data wrapped in `{ }` braces — *Example: `{"user_id": "STU_101", "battery_level": 85}`.*
> - **Push notification (FCM)**: A small message pushed from Google's servers directly to an Android phone even when the app is asleep — *Example: waking up a guard's locked phone.*

### Second 0.0 — Student taps `TRIGGER SOS`
- **Student does:** Taps the big red circular `TRIGGER SOS` button (`mobile_app/lib/main.dart:1247-1284`).
- **Code does:** `_startCountdown()` (`mobile_app/lib/main.dart:271-298`) fires `HapticFeedback.heavyImpact()`, switches `_screenState` to `SosScreenState.countdown`, sets `_secondsRemaining = 5`, and starts a 1-second `Timer.periodic`.

### Seconds 1.0 to 5.0 — Haptic countdown window
- **Student does:** Either slides the bottom slider right past 85% to cancel, or waits 5 seconds (`mobile_app/lib/main.dart:1364-1378`).
- **Code does:** Each tick calls `HapticFeedback.heavyImpact()` and decrements `_secondsRemaining` (`4`, `3`, `2`, `1`). On the 5th tick (`_secondsRemaining == 1`), the timer cancels and calls `_executeSosTrigger()` (`mobile_app/lib/main.dart:293-295, 319`).

### Seconds 5.0 to ~6.0 — GPS lock on the student's phone
- **Student does:** Sees a spinner saying `"Locking GPS & Alerting Campus Security..."` (`mobile_app/lib/main.dart:1387-1402`).
- **Code does:** `LocationService.getCurrentLocation()` (`mobile_app/lib/services/location_service.dart:6-45`) checks that GPS is turned on, requests runtime location permission if needed, and calls `Geolocator.getCurrentPosition(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 10))`. If indoors GPS times out after 10s, it falls back to `Geolocator.getLastKnownPosition()`.

### Seconds ~6.0 to ~6.5 — HTTP trigger request to FastAPI
- **Code does:** `ApiService.triggerSos()` (`mobile_app/lib/services/api_service.dart:145-183`) sends an **HTTP POST** (an internet request that creates a new record) with a 10-second timeout to `<baseUrl>/api/v1/sos/trigger` (defaulting to `https://asap-campus-sos.onrender.com/api/v1/sos/trigger`, `mobile_app/lib/main.dart:57`).

**Real example trigger request JSON sent by the app (with fake/benchmark values):**
```json
{
  "user_id": "STU_101",
  "latitude": 26.512300,
  "longitude": 80.232900,
  "timestamp": "2026-12-18T12:00:06.123456Z",
  "battery_level": 85,
  "is_duress": false
}
```
*(Source: `mobile_app/lib/services/api_service.dart:162-169` and `backend/schemas.py:13-19`.)*

### Seconds ~6.5 to ~7.0 — Backend matches Safe Haven, saves incident, queues FCM
Inside `trigger_sos()` (`backend/main.py:122-205`):
1. **Incident ID:** Generates `INC_` + 8 random uppercase hex characters (`INC_A1B2C3D4`, `backend/main.py:123`).
2. **Nearest Safe Haven lookup:** Calls `db.get_sanctuaries_map()` (`backend/db.py:54-68`), then `redis_geo.find_nearby_sanctuaries_redis(..., max_radius_m=500.0, min_radius_m=0.0)` (`backend/redis_geo.py:99-175`). If Upstash Redis responds, `GEOSEARCH` returns all active sanctuaries within 500 m sorted closest-first; if Redis is unavailable, `geo_math.find_nearby_sanctuaries()` computes distances in Python. The backend picks only the single closest match `nearby_havens[0]` (`backend/main.py:139`).
3. **Visual OTP:** Calls `generate_visual_otp()` (`backend/main.py:86-89`) to pick 1 random hex color from `OTP_COLORS` (7 colors) and 1 random two-word phrase from `OTP_ADJECTIVES` (8 words) + `OTP_NOUNS` (8 words).
4. **Database write:** Calls `db.create_incident(incident_record)` (`backend/db.py:184-214`), which inserts a row into the Supabase `incidents` table (`id`, `user_id`, `latitude`, `longitude`, `battery_level`, `is_duress`, `status`, `visual_otp_color`, `visual_otp_code`, `nearest_sanctuary_id`, `created_at`).
5. **Queue background FCM push:** Calls `db.get_responder_fcm_tokens()` (`backend/db.py:145-181`), which queries `users` where `role` is `'guard'` or `'sanctuary_hub'` AND `sanctuaries` where `fcm_token` is not null. If tokens exist, it attaches `fcm_service.send_emergency_push` to FastAPI `BackgroundTasks` so the HTTP response returns immediately without waiting for Google's FCM servers (`backend/main.py:172-194`).

**Real example trigger response JSON (HTTP `201 Created`):**
```json
{
  "incident_id": "INC_A1B2C3D4",
  "status": "ACTIVE",
  "visual_otp_color": "#FFBF00",
  "visual_otp_code": "AMBER FALCON",
  "nearest_haven": {
    "id": "SANC_01",
    "name": "24/7 Library Desk",
    "distance_m": 116.4,
    "latitude": 26.513200,
    "longitude": 80.233500
  }
}
```
*(Source: `backend/main.py:199-205` and `backend/schemas.py:22-28`.)*

### Seconds ~7.0 to ~8.0 — Student screen switches to Active SOS, mic starts, guard phone wakes up
1. **Student phone UI:** Receives the JSON, vibrates (`HapticFeedback.vibrate()`), switches to `_buildActiveBody()` (`mobile_app/lib/main.dart:353-357, 1404`), showing `"Move to 24/7 Library Desk (116.4m away)"` and the colored Visual OTP card (`AMBER FALCON`).
2. **Student audio & foreground service:** Calls `_startAudioAndForegroundService()` (`mobile_app/lib/main.dart:404-419`):
   - `AudioEvidenceService.start()` (`mobile_app/lib/services/audio_evidence_service.dart:105-153`) checks mic permission and starts recording Clip #1 to `<appDocsDir>/asap_audio/asap_<id>_chunk_1_<timestamp>.m4a`.
   - `EmergencyPlatformService.startForegroundService()` invokes Kotlin `AsapForegroundService.start(this)` (`mobile_app/android/app/src/main/kotlin/com/asap/mobile_app/AsapForegroundService.kt:151-154`), showing a silent ongoing notification (`"ASAP Campus Service — Active"`) and acquiring a 4-hour `PARTIAL_WAKE_LOCK`.
3. **Guard phone alarm (parallel, via FCM):** Right after returning HTTP `201`, FastAPI runs `fcm_service.send_emergency_push()` (`backend/fcm_service.py:159-238`), sending an Android `priority="high"` data-only message (`type: "ASAP_SOS"`).
   - On the guard's Android phone, even if the app is closed and the screen is locked, `AsapFirebaseMessagingService.onMessageReceived()` (`AsapFirebaseMessagingService.kt:9-26`) catches the message and calls `AsapAlarmHelper.triggerEmergencyAlert()` (`AsapAlarmHelper.kt:91-148`).
   - `AsapAlarmHelper` lights up the screen for 10s (`acquireScreenWakeLock`), loops an alarm sound on `AudioManager.STREAM_ALARM` (`startAlarmSound`), and posts a `PRIORITY_MAX` notification with `setFullScreenIntent(..., true)` to launch `MainActivity` over the lock screen showing the student ID, haven, Visual OTP, and `"Acknowledge & Silence"` button (`mobile_app/lib/main.dart:977-1089`).

### Seconds ~7 to ~10 — Guard Dashboard updates
- **Code does:** Every `3000 ms` (`3` seconds), `dashboard/index.html:464-542` calls `GET /api/v1/sos/active`. On the next poll tick after the incident is written to Supabase, `pollActiveIncidents()` places a pulsing red marker on the Leaflet map (`renderMapMarkers`) and prepends an incident card in the right sidebar (`buildIncidentCard`) showing student name/ID, battery & GPS, matched Safe Haven, Visual OTP badge, and `"Recording initial 30s audio clip..."`.

### Seconds ~37 and ~60 — Rolling audio clips 1 and 2 finish and upload
- **Second ~37 (30s after recording started):** In `AudioEvidenceService` (`audio_evidence_service.dart:138-222`), `_elapsedSeconds` hits `30`. `_rotateChunk()` stops Clip #1, immediately starts Clip #2 so there is no gap, computes the SHA-256 digest of Clip #1's bytes, and POSTs it to `/api/v1/sos/{incident_id}/audio`. The backend checks the hash, uploads the `.m4a` bytes to Supabase Storage (`sos-audio/<incident_id>_chunk_1.m4a`), inserts a row into `audio_evidence`, and returns `hash_verified: true`. Within 3 seconds, `dashboard/index.html:379-436` appends an HTML `<audio controls>` player with a green `"SHA-256 Verified ✓"` pill.
- **Second ~60:** Clip #2 is ~23 seconds into its 30-second window and will upload around Second ~67.

---

## 4. How Each Feature Works

### a) 5-Second Countdown and Hidden Cancel Slider
> **Definition — State machine:** A rule set where a screen can only be in one named mode at a time — *Example: `idle`, `countdown`, `sending`, or `active`.*

- **Plain words:** Tapping `TRIGGER SOS` does not fire immediately (preventing pocket dials). Instead, it enters a 5-second countdown with silent vibrations so the student can feel it in a pocket or bag without alerting an attacker. To abort, the student must deliberately drag a slider nearly all the way to the right (`>= 85%`), rather than accidentally tapping a button. (Note: the slider itself is **visibly displayed** on the countdown screen; the only truly hidden gesture in the app is a 2-second press-and-hold on the top-right `STU_101 — Student` pill used as a developer escape hatch to exit Duress stealth mode.)
- **Key code path:** `SosScreenState` (`mobile_app/lib/main.dart:21`), `_startCountdown()` (`lines 271-298`), `_buildCountdownBody()` (`lines 1296-1385`), `Slider.onChanged` threshold `value >= 0.85` -> `_abortCountdown()` (`lines 300-317, 1366-1377`), and `_startDevHoldTimer()` (`lines 474-481, 683-686`).
- **One limitation:** There is no hardware trigger (such as 4x power button presses or a Bluetooth fob) implemented; the student must unlock the phone, open the app, and tap the on-screen button.

### b) Finding the Nearest Safe Haven (Haversine, Redis GEO, and Fallbacks)
> **Definitions:**
> - **Haversine formula:** A trigonometry equation that calculates the shortest distance between two GPS coordinates along Earth's curved sphere — *Example: `26.5123, 80.2329` to `26.5132, 80.2335` is `116.4 m`.*
> - **Redis GEO:** An in-memory database feature that indexes coordinates on a fast spatial grid so "everything within 500 m" finishes in milliseconds — *Example: `GEOSEARCH sanctuaries FROMLONLAT 80.2329 26.5123 BYRADIUS 500 m`.*

- **Plain words:** When an SOS arrives, the backend asks Upstash Redis GEO for all active Safe Havens within 500 meters, sorted closest-first, and picks the #1 nearest one. If Redis is unconfigured or times out (3s socket timeout), the backend silently falls back to looping through the sanctuaries in Python with the Haversine formula (`EARTH_RADIUS_METERS = 6,371,000`). If the student's phone itself is offline, the mobile app runs the exact same Haversine math locally against its SQLite `cached_sanctuaries` table (or hardcoded `defaultSeedSanctuaries`).
- **Key code path:**
  - Server boot seeding: `lifespan()` (`backend/main.py:34-48`) -> `redis_geo.seed_sanctuaries_redis()` (`backend/redis_geo.py:65-96` using `(longitude, latitude, id)` order!).
  - Online lookup: `trigger_sos()` (`backend/main.py:126-147`) -> `redis_geo.find_nearby_sanctuaries_redis()` (`backend/redis_geo.py:99-175`) -> fallback `geo_math.find_nearby_sanctuaries()` (`backend/geo_math.py:86-112`).
  - Offline phone lookup: `OfflineQueueService.getCachedSanctuaries()` (`offline_queue_service.dart:137-148`) -> `LocalGeoMath.findNearestHaven()` (`local_geo_math.dart:144-169`).
- **One limitation:** Distance is straight-line ("as the crow flies"), not walking path around buildings/walls, and only the single closest haven (`nearby_havens[0]`) is returned. Also, `geo_math.py` and `redis_geo.py` support a `min_radius_m=15.0` "donut geofence" (skipping a haven you are already standing inside), but `backend/main.py:131` passes `min_radius_m=0.0`, so donut exclusion is disabled in live requests.

### c) Visual OTP (Generation, Display, and Recipients)
> **Definition — Visual OTP (One-Time Password):** A one-time bright color and two-word code shared simultaneously with the victim and the responder so they can recognize each other safely from afar without shouting names — *Example: a `#FFBF00` amber screen reading `AMBER FALCON`.*

- **Plain words:** When the backend creates an incident, it randomly picks 1 of 7 neon/high-contrast colors and 1 two-word phrase from 8 adjectives × 8 nouns (64 combinations total). Both phones compute black or white text automatically using color luminance (`> 0.5` -> black text, else white) so the words stay readable.
- **Who receives it:**
  1. **Student phone:** Receives `visual_otp_color` and `visual_otp_code` in the `POST /api/v1/sos/trigger` response (`backend/main.py:202-203`) and can tap the card to open `FullScreenVisualOtpScreen` (`mobile_app/lib/main.dart:1673-1763`).
  2. **All registered FCM responders (`guard` and `sanctuary_hub`):** Receive `visual_otp_color` and `visual_otp_code` inside the FCM `data_payload` (`backend/fcm_service.py:188-189`), shown in `_buildGuardAlertBody()` (`mobile_app/lib/main.dart:1042-1073`).
  3. **Guard Dashboard:** Receives them from `GET /api/v1/sos/active` and draws a colored badge inside each incident card and map popup (`dashboard/index.html:343-354, 453`).
  - *(Note: Nearby students do NOT receive the Visual OTP.)*
- **Key code path:** `OTP_COLORS` / `OTP_ADJECTIVES` / `OTP_NOUNS` / `generate_visual_otp()` (`backend/main.py:72-89`), `FullScreenVisualOtpScreen` (`mobile_app/lib/main.dart:1673-1763`), `_buildGuardAlertBody()` (`mobile_app/lib/main.dart:977-1089`).
- **One limitation:** There are only 64 two-word combinations (and 7 colors), meaning two simultaneous campus emergencies have a 1-in-64 chance of sharing the same phrase; additionally, an offline SOS displays a fake placeholder (`#D29922` / `"OFFLINE QUEUED"`) until connectivity returns and syncs (`mobile_app/lib/main.dart:387-388`).

### d) Duress PIN
> **Definition — Duress PIN:** A secret second password you type when an attacker forces you to "cancel" an emergency alert; it pretends to turn off the app while secretly keeping the alarm alive — *Example: `1234` genuinely stops the SOS, while `9999` fakes cancellation.*

- **Plain words:**
  - **Student phone:** When the student taps `"Deactivate SOS (Enter PIN)"` and enters `9999`, the dialog closes, returns the app to the normal-looking idle home screen (`_isFakeIdleStealth = true`), pops up a green message `"Alert Cancelled — System Normal"`, and hides both the role toggle and the amber offline-queue banner. Meanwhile, `_audioService.stop()` and `stopForegroundService()` are **not** called, so the microphone keeps recording 30-second `.m4a` clips and uploading them silently in the background (`mobile_app/lib/main.dart:550-569, 1219-1244`). (Holding the top-right `STU_101 — Student` pill for 2 seconds triggers `_forceDevStopStealth()` to exit stealth mode cleanly during testing.)
  - **Backend:** `cancel_sos()` (`backend/main.py:253-276`) compares the PIN against `user_info["duress_pin"]` (default `'9999'`). On match, it updates the incident in Supabase (`is_duress = True`, `status = "ACTIVE"`) and returns `{"action": "FAKE_CANCEL_CONTINUE_SILENTLY", "status": "ACTIVE"}` (`HTTP 200`). If `9999` was entered offline, `markPendingSosDuress()` (`offline_queue_service.dart:177-185`) sets `is_duress = 1` in SQLite so when synced later, `trigger_sos` creates the incident directly with `status = "DURESS_ACTIVE"` (`backend/main.py:151`).
  - **Dashboard:** Within 3 seconds, `dashboard/index.html:514-519` notices `inc.is_duress` changed from `false` to `true`, rebuilds that incident card with a red border and a flashing red header banner: `"🚨 CODE RED — DURESS PIN TRIGGERED"` / `"SILENT SURVEILLANCE"` (`dashboard/index.html:73-79, 273-283`).
- **One limitation:** `cancel_sos()` does **not** send a new FCM push to guards when `9999` is entered mid-incident (`backend/main.py:267-271`), and the guard's Android alert UI doesn't parse `is_duress` (`emergency_platform_service.dart:3-39`); plus on Android 12+, the OS itself shows a green microphone dot and the `"ASAP Campus Service — Active"` notification remains in the shade.

### e) Audio Evidence (Chunking, SHA-256 Hashing, and What "Verified" Proves)
> **Definition — SHA-256 hash:** A mathematical fingerprint of a file's exact bytes (64 hex characters); changing even 1 byte produces a completely different fingerprint — *Example: `"hello"` -> `"2cf24dba..."`.*

- **Plain words:** As soon as an SOS is active, the phone records mono AAC audio (`.m4a`, `64 kbps`, `44.1 kHz`) into the app's private documents folder (`asap_audio/`). Every 30 seconds (`chunkSeconds = 30`), it stops the finished file, immediately starts the next chunk so nothing is missed, reads the finished file's bytes, calculates its SHA-256 hash, and uploads both file and hash to `/api/v1/sos/{incident_id}/audio`. On the server, FastAPI reads the uploaded bytes, computes its own SHA-256 hash (`server_hash`), sets `hash_verified = (server_hash == client_sha256_hash)`, saves the `.m4a` file into Supabase Storage (`sos-audio`), and inserts metadata into `audio_evidence`. If upload succeeds (`status == "saved"`), the phone deletes the local `.m4a` copy (`audio_evidence_service.dart:311-313`). Clips shorter than `2` seconds when stopped are discarded (`minStopUploadSeconds = 2`, `line 55`).
- **What `"SHA-256 Verified ✓"` really proves — and does NOT prove:**
  - **Proves:** The bytes stored by the server match the bytes the sender claims to have hashed — i.e., **no accidental network corruption or silent in-transit tampering** between hashing and server receipt.
  - **Does NOT prove:** That the audio genuinely came from a real student's microphone at that time or wasn't forged beforehand. Because there is no private cryptographic signature (no device key, Play Integrity check, or chained hash linking chunk *N* to chunk *N-1*) and no authentication on the upload route, an attacker could upload any pre-recorded `.m4a` file with its matching SHA-256 and get `hash_verified: true`. Also, if a hash *fails* verification, `backend/main.py:230-245` still stores the file and returns `status: "saved"` (`hash_verified: false`), and the phone still deletes its local copy (`audio_evidence_service.dart:311-312`).
- **Key code path:** `AudioEvidenceService` (`mobile_app/lib/services/audio_evidence_service.dart:53-354`), `ApiService.uploadAudioChunk()` (`api_service.dart:186-225`), `upload_audio_evidence()` (`backend/main.py:208-245`), `db.save_audio_evidence()` (`backend/db.py:253-301`).
- **One limitation:** Recording runs inside the Flutter/Dart timer and `record` plugin (`AudioEvidenceService`), not inside native Kotlin; if the app UI is swiped away from Android Recents, recording stops immediately.

### f) Offline Queue and SMS Fallback
> **Definition — SQLite:** A lightweight file-based database built directly into Android/iOS phones so an app can save structured tables without internet — *Example: saving unsent alerts in `asap_offline.db`.*

- **Plain words:** If `ApiService.triggerSos()` fails (no signal, Airplane Mode, or a backend timeout >10s), the phone saves the alert into a local SQLite table (`pending_sos`), calculates the nearest Safe Haven locally via Haversine using SQLite's `cached_sanctuaries`, shows an amber `"Offline Queue"` banner, and keeps recording 30-second audio clips whose file paths and hashes are saved into `pending_audio`. When `connectivity_plus` detects internet returning (or the user taps `"Retry Sync Now"` or `"Test Connection"`), `OfflineQueueService.flushPending()` first POSTs every row in `pending_sos` to `/api/v1/sos/trigger` to get real server `INC_...` IDs, attaches those IDs to queued `pending_audio` rows, uploads each `.m4a` clip in order, and deletes local files/rows once `"saved"`.
- **SMS Fallback (what the user must tap):** On an `OFFLINE_...` active screen, an amber `"Send Offline SOS via SMS"` button appears (`mobile_app/lib/main.dart:1635-1650`). Tapping it constructs an `sms:<phone>?body=...` URI containing `ASAP_SOS|<user_id>|<lat>,<lon>|MoveTo:<haven_id>` (directed to the nearest haven's `contact_phone`, or a build-time fallback such as `+91XXXXXXXXXX` when `--dart-define=ASAP_FALLBACK_SMS_NUMBER=...` is set; no default number exists anywhere in the code) and opens Android's SMS app via `url_launcher`. **Android does not allow apps without special SMS permissions to send texts silently, so the user MUST tap the "Send" arrow inside their SMS app.** (If no SMS app is installed, ASAP copies the phone number and SOS text to the clipboard.)
- **Key code path:** `OfflineQueueService` (`mobile_app/lib/services/offline_queue_service.dart:40-403`), `_executeSosTrigger()` catch block (`mobile_app/lib/main.dart:360-401`), `_sendOfflineSmsFallback()` (`lines 421-472`), `LocalGeoMath.buildOfflineSmsUri()` (`local_geo_math.dart:172-199`).
- **One limitation:** There is no backend SMS webhook (unlike the Twilio plan in `PROJECT_PLAN.md:57`), so sending an SMS does **not** put the alert on the Guard Dashboard or ring guard phones via FCM — it only sends a plain text message to the haven's demo phone number. (Also see the **Offline-Cancel Bug** in Section 8.)

### g) Lock-Screen Alarm and Foreground Service on Android
> **Definitions:**
> - **Foreground service:** A special Android background task that displays a permanent status-bar notification so Android knows the user wants it kept alive and avoids killing it — *Example: `"ASAP Campus Service — Active"`.*
> - **WakeLock:** A power switch an app requests from Android to stop the CPU or screen from going to sleep — *Example: `PARTIAL_WAKE_LOCK` keeps CPU awake while screen is off; `SCREEN_BRIGHT_WAKE_LOCK | ACQUIRE_CAUSES_WAKEUP` turns the screen on.*
> - **`STREAM_ALARM`:** Android's dedicated audio channel for alarm clocks, which rings loudly even when phone ringer/notifications are set to Silent or Vibrate — *Example: morning alarm ringing on a muted phone.*

- **Plain words:** There are two separate native Kotlin mechanisms:
  1. **Student protection (`AsapForegroundService`):** Starts when an SOS activates. It posts a silent low-priority notification (`"ASAP Campus Service — Active"`) declared with `foregroundServiceType="microphone|location"` and holds a 4-hour `PARTIAL_WAKE_LOCK` so Android's Doze battery saver won't freeze the app process while recording.
  2. **Guard wakeup (`AsapFirebaseMessagingService` + `AsapAlarmHelper` + `MainActivity`):** When an `ASAP_SOS` data push arrives on a guard phone — even if the app is terminated and the phone is locked — Kotlin receives it without waiting for Flutter, acquires a 10-second screen wake lock to light up the display, creates an `IMPORTANCE_HIGH` notification channel with `setBypassDnd(true)`, starts looping the device's alarm ringtone on `AudioManager.STREAM_ALARM` (falling back to `ToneGenerator` emergency tones if no ringtone URI exists), and fires a `fullScreenIntent` to launch `MainActivity` (which sets `setShowWhenLocked(true)` and `setTurnScreenOn(true)`).
- **Key code path:** `AsapForegroundService.kt:19-163`, `AsapFirebaseMessagingService.kt:7-27`, `AsapAlarmHelper.kt:22-286`, `MainActivity.kt:19-171`, `AndroidManifest.xml:28-65`.
- **One limitation:** On Android 14+ (API 34+), Android restricts `USE_FULL_SCREEN_INTENT` by default for non-dialer/non-clock apps unless the user enables `"Allow Full-Screen Lock Display"` in Settings (the app checks this and shows a yellow prompt button in Guard Mode, `mobile_app/lib/main.dart:897-930`). Additionally, `AsapForegroundService` does not actually run audio or GPS in Kotlin — it relies on `MainActivity`'s Flutter engine staying alive.

### h) Guard Dashboard
> **Definitions:**
> - **Polling:** A client repeatedly asking the server "anything new?" on a fixed timer — *Example: calling `/api/v1/sos/active` every 3,000 ms.*
> - **Leaflet.js:** An open-source JavaScript library for interactive web maps (using OpenStreetMap tiles here) — *Example: plotting green Safe Haven dots and pulsing red SOS pins.*

- **Plain words:** `dashboard/index.html` is a single self-contained web page served directly by FastAPI at `/dashboard` (`backend/main.py:299-306`). On load, it centers an OpenStreetMap Leaflet map (dark-inverted via CSS filter) on `[26.5123, 80.2329]`, fetches `/api/v1/sanctuaries` once to draw 6 green Safe Haven dots, and starts polling `GET /api/v1/sos/active` every **3 seconds** (with a 4s timeout). Each active incident appears as a pulsing red map pin plus a sidebar card showing status (`ACTIVE` or `DURESS_ACTIVE`), flashing `CODE RED — DURESS PIN TRIGGERED` banner if `is_duress` is true, student name & ID, battery & GPS, matched Safe Haven + distance, colored Visual OTP badge, and an `<audio controls>` player for each `.m4a` chunk with a `"SHA-256 Verified ✓"` or `"Hash Mismatch ⚠️"` badge. It carefully tracks mounted audio keys (`renderedAudioKeys`) so 3-second polling never interrupts an audio clip you are listening to.
- **Key code path:** `serve_dashboard()` (`backend/main.py:299-306`), `dashboard/index.html:157-544` (`loadSanctuaries`, `buildIncidentCard`, `syncAudioClips`, `renderMapMarkers`, `pollActiveIncidents`).
- **One limitation:** Uses 3-second HTTP polling (not WebSockets), has no authentication/login screen, displays static initial SOS coordinates (no moving breadcrumb trail), and cannot resolve/acknowledge incidents from the browser UI.

---

## 5. Data and Privacy Inventory (for DPDP Act Discussion)

> **Context:** Under India's **Digital Personal Data Protection (DPDP) Act, 2023**, a student's name, campus ID, precise GPS location, voice audio, and device push token are **personal data** requiring clear purpose limitation, explicit consent/notice, security safeguards, retention limits, and access controls (`(inferred)` legal mapping to DPDP principles; legal conclusions `(unverified)`).

| Data Type | Collected / Generated Where | Stored Where | Retention / Deletion Today | Who Can Access It Today | Current Protection Gaps |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **User Profile & PINs** (`campus_reg_id`, `full_name`, `role`, `real_pin`, `duress_pin`) | Seeded in `backend/schema.sql:82-89`; upserted on FCM register (`backend/db.py:124-137`) | Supabase `users` table (plus `MOCK_USERS` in `backend/db.py:21-24`) | Kept **indefinitely** (no TTL or delete endpoint) | Anyone with Supabase service-role access; `full_name` & `campus_reg_id` exposed publicly via `GET /api/v1/sos/active` | **Plaintext PINs** (`'1234'`, `'9999'`) in DB (`schema.sql:13-14`), no password/salt/hash; no Row-Level Security (RLS) policies in `schema.sql`. |
| **FCM Push Token / FID** (`fcm_token`) | Mobile device via `FirebaseMessaging` (`fcm_client_service.dart:83-105`) | Supabase `users.fcm_token` or `sanctuaries.fcm_token` (or `local_fcm_tokens` in mock) | Overwritten on re-register; never deleted | Backend service role; **any unauthenticated caller** can overwrite any `campus_reg_id` token via `POST /api/v1/users/fcm-token` | **Account hijacking risk:** attacker can register `GRD_01` or `role: "guard"` to receive student SOS alerts (`backend/main.py:102-113`). |
| **GPS Coordinates** (`latitude`, `longitude`) | Android GPS via `Geolocator` (`location_service.dart:31-41`) | Supabase `incidents` table; mobile SQLite `pending_sos` while offline; FCM `data_payload` | Kept **indefinitely** in Supabase `incidents` (even after `RESOLVED`); deleted from SQLite after sync | **Public/unauthenticated** via `GET /api/v1/sos/active` for any active incident (`backend/main.py:280-286`), plus all registered FCM responders | **No auth on `/api/v1/sos/active`**; SQLite DB on phone is unencrypted; Android `usesCleartextTraffic="true"` allows HTTP if URL isn't HTTPS. |
| **Audio Evidence Recordings** (`.m4a` voice clips + `sha256_hash` + `recorded_at`) | Android microphone via `record` (`audio_evidence_service.dart:155-175`) | Temporarily in phone app dir `asap_audio/` & SQLite `pending_audio`; uploaded to Supabase Storage bucket `sos-audio` + `audio_evidence` table | Local phone `.m4a` deleted after `"saved"` (`audio_evidence_service.dart:311-313`); **cloud `.m4a` & DB rows kept indefinitely** (cascade delete only if `incidents` row manually deleted) | **Publicly accessible!** Verified live that Supabase `sos-audio` bucket has **`public: True`**, and `GET /api/v1/sos/active` leaks every active `audio_url` | **Severe DPDP exposure:** anyone with the predictable filename (`INC_<8HEX>_chunk_<N>.m4a`) or reading `/api/v1/sos/active` can play/download raw voice recordings without login; files are unencrypted at rest on phone & cloud. |
| **Incident Metadata** (`incident_id`, `status`, `is_duress`, `visual_otp_*`, hardcoded `battery_level`, `created_at`) | Generated in `trigger_sos` (`backend/main.py:123-168`) | Supabase `incidents` table | Kept **indefinitely** | **Public/unauthenticated** via `GET /api/v1/sos/active` (while `ACTIVE`/`DURESS_ACTIVE`) and FCM push | No auth on trigger, audio upload, active feed, or cancel; open CORS (`allow_origins=["*"]`). |
| **SMS Fallback Text** (`ASAP_SOS\|user\|lat,lon\|MoveTo:haven`) | Built on phone (`mobile_app/lib/main.dart:427`) | Android SMS app / carrier SMS / clipboard if no SMS app | Carrier & local SMS app retention | Recipient phone (`contact_phone` or `+91XXXXXXXXXX` via build define; no default number exists in code) and telecom carrier | Sent as unencrypted plain-text GSM SMS (not encrypted despite `PROJECT_PLAN.md:49` mentioning encrypted SMS). |

**DPDP Act Key Missing Items Today:** No privacy notice or consent screen in the Flutter app (only OS runtime dialogs for GPS, Mic, Notifications); no data retention / auto-purge schedule (e.g., 24h or 30-day cleanup); no user-initiated data erasure endpoint; no encryption of local `.m4a`/SQLite files; and public read access on both `/api/v1/sos/active` and the `sos-audio` bucket.

---

## 6. What Is Real vs Mock vs Hardcoded

### Hardcoded / Demo Items in the Code
| Item | Hardcoded Value | Where It Lives |
| :--- | :--- | :--- |
| **Demo Student ID** | `'STU_101'` (name `'Student A'`) | `mobile_app/lib/main.dart:53`; `mobile_app/lib/services/api_service.dart:232`; `backend/db.py:22`; `backend/schema.sql:83` |
| **Demo Guard ID & Role** | `'GRD_01'`, role `'guard'` | `mobile_app/lib/main.dart:217-218` |
| **Default PINs** | Real PIN `'1234'`, Duress PIN `'9999'` | `mobile_app/lib/main.dart:1805, 1812` (offline); `backend/schema.sql:13-14`; `backend/db.py:22-23, 90, 134-135`; `backend/main.py:261-262` |
| **Battery Level** | Always `85` (`85%`) — never reads real device battery | `mobile_app/lib/services/api_service.dart:150`; `mobile_app/lib/main.dart:376`; `mobile_app/lib/services/offline_queue_service.dart:155` |
| **Default Backend URL** | `'https://asap-campus-sos.onrender.com'` (editable in UI text box) | `mobile_app/lib/main.dart:56-58, 1167` |
| **Campus Center Coordinates** | `26.5123, 80.2329` (IIT Kanpur area coordinates, `(inferred)`) | `dashboard/index.html:159`; `backend/tests/test_geo_math.py:9-10`; `backend/.env:22-23` (`CAMPUS_LAT`, `CAMPUS_LON` — note: Python code does not actually read these env vars) |
| **6 Seeded Safe Havens** | `SANC_01` `24/7 Library Desk` (`26.513200, 80.233500`, `+91XXXXXXXXXX`)<br>`SANC_02` `Campus Health Center` (`26.511000, 80.231500`, `+91XXXXXXXXXX`)<br>`SANC_03` `Night Canteen` (`26.514500, 80.234800`, `+91XXXXXXXXXX`)<br>`SANC_04` `Girls Hostel Security Booth` (`26.515500, 80.231000`, `+91XXXXXXXXXX`)<br>`SANC_05` `Boys Hostel Security Gate` (`26.509000, 80.236000`, `+91XXXXXXXXXX`)<br>`SANC_06` `Campus Main Gate Guardhouse` (`26.518500, 80.238000`, `+91XXXXXXXXXX`) | Historical snapshot; current codebase loads sanctuary contacts from campus config/Supabase with no default numbers in source |
| **Fallback SMS Gateway Phone** | `'+91XXXXXXXXXX'` (placeholder only — no default number exists anywhere in the code; `kFallbackSmsGatewayNumber` defaults to `''`) | `packages/asap_core/lib/models.dart` (`--dart-define=ASAP_FALLBACK_SMS_NUMBER`) |
| **Test Lock-Screen Alert Payload** | `INC_LOCK_TEST`, `STU_101`, `24/7 Library Desk`, `116.4`, `#FFBF00`, `AMBER FALCON` | `mobile_app/lib/main.dart:583-590`; `AsapAlarmHelper.kt:111-116` |
| **Mock Mode Flag** | `ASAP_USE_LOCAL_MOCK=1` (bypasses Supabase, Redis, and FCM for `pytest`) | `backend/env_loader.py:19`; `backend/db.py:29-30`; `backend/redis_geo.py:23-24`; `backend/fcm_service.py:21-22`; `backend/tests/test_api.py:16` |

### Cloud Deployment & Connection Status (Verified During This Review)
| Service | Current Status | Exactly What Was Verified |
| :--- | :--- | :--- |
| **Render Backend** (`https://asap-campus-sos.onrender.com`) | **DEPLOYED & LIVE (free-tier cold-starts!)** | First `GET /health` with a 20s timeout hit `ReadTimeout` (waking up a sleeping free-tier instance, `render.yaml:5`); a follow-up request with 65s timeout returned `HTTP 200 {"status":"ASAP backend alive"}`, and `GET /api/v1/sanctuaries` returned `HTTP 200` with `6` sanctuaries. *(Whether Render's cloud dashboard env vars are wired to live Supabase/Redis/FCM vs in-memory fallback cannot be read externally without triggering a live write, so Render's internal cloud env-var state is `(unverified)`.)* |
| **Supabase (PostgreSQL + Storage)** | **CONNECTED & LIVE** (via `backend/.env`) | `backend/.env` contains non-placeholder `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY`. Live test queried Supabase directly: `6` active rows in `sanctuaries`, `2` rows in `users` (`STU_101` student with no FCM token; `GRD_01` guard **with** an FCM token registered), `7` existing rows in `incidents`, and Storage bucket `sos-audio` exists with **`public: True`**. |
| **Upstash Redis GEO** | **CONNECTED & LIVE** (via `backend/.env`) | `backend/.env` contains a non-placeholder `UPSTASH_REDIS_URL`. Live TLS connection succeeded (`ping() == True`) and the `sanctuaries` GEO sorted set contains **`6`** entries (`zcard == 6`). |
| **Firebase / FCM** | **CONFIGURED & READY** (locally & in Android app) | `backend/.env` sets `FIREBASE_CREDENTIALS_PATH`, `backend/firebase-service-account.json` exists with all required service-account fields, `fcm_service.is_fcm_ready()` returned `True`, `mobile_app/android/app/google-services.json` exists with `project_info` & `client`, and `GRD_01` already has a live FCM token stored in Supabase. *(End-to-end delivery from Render to a live Android handset was not triggered during this read-only audit: `(unverified)`.)* |

---

## 7. Checking Your Slide Claims Against the Code

| Slide Claim | Verdict | Evidence from Code | Exact Honest Wording to Use |
| :--- | :--- | :--- | :--- |
| **"Alert goes to guard dashboard and verified Safe Havens within 500 m"** | **PARTLY** | `backend/main.py:127-147` finds the nearest haven within 500 m and sends it to the dashboard (`/api/v1/sos/active`). However, `db.get_responder_fcm_tokens()` (`backend/db.py:145-181`) fetches **all** `guard` & `sanctuary_hub` FCM tokens regardless of distance, only `1` nearest haven is returned (not all within 500 m), and currently only `GRD_01` has a token. | *"The alert pops up on the central Guard Dashboard and routes the student to the closest verified Safe Haven within 500 m; push alerts go to all registered responder devices, with per-haven 500 m push filtering planned next."* |
| **"5-second countdown with hidden cancel slider"** | **PARTLY** | `mobile_app/lib/main.dart:271-298, 1345-1380` implements a 5s haptic countdown and a swipe-to-cancel slider (`>= 0.85`). However, the slider is **clearly visible** on screen (`"SLIDE RIGHT TO CANCEL SOS >>>"`), not hidden. (Only the 2s hold on the top-right pill for dev stealth exit is hidden.) | *"5-second silent haptic countdown with a swipe-right cancel slider (85% drag threshold) to prevent accidental pocket cancellation."* |
| **"Visual OTP is shown on both the victim and responder phones and can be checked from 10 m"** | **VERIFIED** *(with offline caveat)* | `backend/main.py:72-89` picks 1 of 7 colors + 1 of 64 two-word codes; shown on victim phone + expandable `FullScreenVisualOtpScreen` (`fontSize: 52`, `"HOLD UP TO GUARD AT 10 METERS"`, `mobile_app/lib/main.dart:1673-1763`), on responder phone (`fontSize: 40`, `lines 1042-1073`), and on the dashboard (`dashboard/index.html:343-354`). Offline mode shows `"OFFLINE QUEUED"` until synced. | *"When online, both the student's and responder's phones (and the dashboard) display a synchronized high-contrast color and two-word Visual OTP that expands full-screen for ~10 m visual matching."* |
| **"Duress PIN shows 'Alert Cancelled' but keeps recording and alerting silently"** | **VERIFIED** *(with OS caveat)* | Entering `9999` triggers `FAKE_CANCEL_CONTINUE_SILENTLY` (`backend/main.py:267-271`), shows `"Alert Cancelled — System Normal"` (`mobile_app/lib/main.dart:557-568, 1233`), keeps `_audioService` & `AsapForegroundService` running, and flashes `"CODE RED — DURESS PIN TRIGGERED"` on the dashboard (`dashboard/index.html:273-283`). Caveat: Android's mic indicator & foreground notification stay visible, and entering `9999` mid-SOS does not re-push FCM to guard phones. | *"Entering the Duress PIN (`9999`) fakes an 'Alert Cancelled — System Normal' screen while secretly continuing 30s audio uploads and flagging a flashing CODE RED banner on the Guard Dashboard."* |
| **"30-second audio chunks hashed with SHA-256 and verified on the server"** | **VERIFIED** *(integrity only)* | `AudioEvidenceService` records 30s AAC-LC `.m4a` chunks (`audio_evidence_service.dart:54, 168-174`), computes `sha256` (`line 280`), and uploads via multipart POST; `backend/main.py:226-245` recomputes SHA-256 and sets `hash_verified`. Caveat: verifies upload integrity, not hardware origin signing. | *"Rolling 30-second `.m4a` audio chunks are SHA-256 hashed on the phone and verified on the server for upload integrity (tamper detection in transit)."* |
| **"Works offline: queues SOS and audio, syncs on reconnect, SMS fallback"** | **PARTLY** | SQLite `pending_sos` + `pending_audio` + local Haversine routing + auto-flush on `onConnectivityChanged` + `sms:` composer are built (`offline_queue_service.dart`, `local_geo_math.dart`). Caveats: SMS opens the SMS app so the student must tap Send; backend has no SMS webhook to update the dashboard; and cancelling an offline SOS with `1234` after ≥2s of recording leaves it queued (bug). | *"If the phone is offline, it routes locally via cached Haversine math, queues the SOS and 30s audio clips in SQLite to auto-sync on reconnect, and pre-fills an emergency SMS the user can tap to send."* |
| **"Lock-screen alarm that works even when the phone is silent"** | **VERIFIED** *(Android 14+ permission caveat)* | `AsapAlarmHelper.kt:130-265` uses `STREAM_ALARM` + `USAGE_ALARM`, `setBypassDnd(true)`, 10s `SCREEN_BRIGHT_WAKE_LOCK`, `PRIORITY_MAX`, and `setFullScreenIntent`, plus `setShowWhenLocked(true)` in `MainActivity.kt:154`. Android 14+ requires the user to grant Full-Screen Intent permission if not auto-granted. | *"Guard phones receive a high-priority data-only FCM push handled in native Kotlin that wakes the locked screen and rings on Android's `STREAM_ALARM` channel to bypass Silent/DND mode (once alarm/full-screen permissions are granted)."* |
| **"Live map on the guard dashboard"** | **PARTLY** | `dashboard/index.html:167-175, 438-462, 542` renders an OpenStreetMap Leaflet map with Safe Haven markers and pulsing SOS pins refreshed every 3s. However, SOS pins stay at the trigger coordinate — **there is no live moving GPS trail**. | *"A Leaflet campus map on the Guard Dashboard polls every 3 seconds to show active SOS trigger locations and Safe Haven hubs."* |
| **"Guards and hubs get a push notification (FCM)"** | **PARTLY** | `backend/db.py:157-177` queries both `users` (`guard`, `sanctuary_hub`) and `sanctuaries.fcm_token`, and `fcm_service.py` sends high-priority pushes. However, the app only registers `GRD_01` (`guard`) with no Safe Haven hub onboarding screen (`main.dart:217-218`), and in Supabase today only `GRD_01` has an FCM token. | *"The backend supports FCM wake pushes to both guard and Safe Haven tokens; in the current MVP setup, the responder toggle registers the Guard device (`GRD_01`), while Safe Haven hub device onboarding is next."* |
| **"30 automated tests pass"** | **VERIFIED** *(mocked/unit)* | Ran today: `pytest backend/tests -v` with `ASAP_USE_LOCAL_MOCK=1` passed **21/21** (`12` API, `4` geo math, `5` Redis GEO in `0.38s`); `flutter test` passed **9/9** (`widget_test.dart`, plus `0` issues in `flutter analyze`). **21 + 9 = 30 tests pass.** Note: backend tests run in isolated in-memory mock mode and Flutter tests use mock HTTP/FFI SQLite. | *"30 automated unit, API, and widget tests pass (21 FastAPI/geo/Redis tests in isolated mock mode + 9 Flutter widget/SQLite tests)."* |

### Planned / Buzzword Features Checked Against Code
- **Witness Mode:** **NOT IMPLEMENTED** — zero code or UI exists.
- **Alerts to nearby peers:** **NOT IMPLEMENTED** — student FCM tokens are explicitly excluded from responder pushes (`backend/db.py:160`, verified by `test_register_fcm_token_and_dispatch_on_sos` in `backend/tests/test_api.py:224-244`).
- **Live GPS streaming:** **NOT IMPLEMENTED** — `LocationService.getCurrentLocation()` runs once at trigger (`location_service.dart:31`); no WebSocket or `getPositionStream()` exists (despite WebSockets appearing in `PROJECT_PLAN.md:62`).
- **Battery reporting:** **PARTLY / HARDCODED** — backend database and dashboard display `battery_level`, but the mobile app always sends `85` (`api_service.dart:150`, `main.dart:376`) and has no battery sensor package.
- **112 / ERSS integration:** **NOT IMPLEMENTED** — only mentioned in `PROJECT_PLAN.md:9, 81`; no API call or dialer trigger exists (offline SMS fallback uses a campus haven phone or optional `--dart-define=ASAP_FALLBACK_SMS_NUMBER=+91XXXXXXXXXX`; no default number exists anywhere in the code).
- **Authentication:** **NOT IMPLEMENTED** — no login, passwords, JWTs, or RLS; user IDs (`STU_101`, `GRD_01`) and PINs (`1234`, `9999`) are hardcoded defaults.

---

## 8. Known Bugs and Risks (Ranked by Likelihood a Mentor Finds Them)

### 1. No Authentication, Open Public Endpoints & Public Audio Bucket *(Very Likely)*
- **Where:** `backend/main.py:97-296`, `backend/db.py:282-287`, `mobile_app/lib/main.dart:53, 217`.
- **Impact:** Anyone who knows the Render URL can read all active alerts, GPS coordinates, student names, and public `.m4a` voice recordings via `GET /api/v1/sos/active`, spoof fake SOS alerts for any user, cancel someone else's SOS using default PIN `1234`, or register their phone as a guard (`POST /api/v1/users/fcm-token`) to steal live student SOS pushes.
- **Simplest fix:** Add Bearer JWT verification (e.g., Supabase Auth) on every `/api/v1/...` route, restrict `GET /api/v1/sos/active` and `/api/v1/users/fcm-token` to authenticated guard/admin roles, make the `sos-audio` bucket private (`public = False`), and return time-limited signed URLs.

### 2. Render Free-Tier Cold Start Exceeds Mobile/Dashboard Timeouts *(Very Likely in Live Demo)*
- **Where:** `render.yaml:5` (`plan: free`), `api_service.dart:130` (5s health timeout), `api_service.dart:171` (10s trigger timeout), `dashboard/index.html:467` (4s poll timeout).
- **Impact:** Observed directly today: waking a sleeping Render free-tier container took >20s (`ReadTimeout`). If a mentor asks you to demo from a cold backend, `Test Connection` fails, the dashboard says `Backend unreachable`, and `TRIGGER SOS` falsely drops into `QUEUED_OFFLINE` mode even on Wi-Fi!
- **Simplest fix:** Wake `https://asap-campus-sos.onrender.com/health` 60 seconds before any demo (and refresh `/dashboard`), increase `triggerSos` timeout to `30s` as a stopgap, or upgrade off the free sleep tier for production.

### 3. The Offline-Cancel Bug *(Likely if Mentor Asks "What If I Cancel Offline?")*
- **Where:** `mobile_app/lib/main.dart:527-533, 1804-1823` and `mobile_app/lib/services/offline_queue_service.dart:187-204`.
- **Impact:** Two failure paths:
  1. If you trigger an SOS **offline**, wait **≥2 seconds** (so Clip #1 saves to `pending_audio`), and then enter the Real PIN `1234`, `discardPendingSosIfEmpty(localId)` sees `audioCount > 0` and **refuses to delete `pending_sos`**. When internet reconnects, the already-cancelled SOS still uploads to the server, triggers guard alarms, and shows up on the dashboard!
  2. Conversely, if an SOS was triggered **online** (`INC_...`) and the phone then enters a dead zone, entering `1234` calls `ApiService.cancelSos()` over HTTP and fails — trapping the student on the Active SOS screen unable to cancel until signal returns.
- **Simplest fix:** Add `discardPendingSosAndAudio(localId)` when `1234` is entered on an `OFFLINE_` incident (deleting both `pending_sos` and `pending_audio` rows plus local `.m4a` files), and queue offline `cancel` requests in SQLite for already-synced `INC_...` IDs.

### 4. Audio Recording Depends on the Flutter Engine, Not Native Kotlin *(Likely from Technical Mentors)*
- **Where:** `mobile_app/lib/services/audio_evidence_service.dart:57-222` vs `AsapForegroundService.kt:19-145`.
- **Impact:** `AsapForegroundService` only holds a notification and a `PARTIAL_WAKE_LOCK` — it does not record audio or fetch GPS in Kotlin. If the student or an attacker swipes the app out of Android Recents (destroying `MainActivity` and its Dart isolate) or calls `State.dispose()`, recording and uploads stop immediately even though Android restarts the empty foreground service.
- **Simplest fix:** Move the `MediaRecorder` 30s chunking loop and upload/WorkManager queue into native Kotlin inside `AsapForegroundService` (or run a headless background Dart isolate registered with the foreground service).

### 5. Hardcoded Battery (`85%`) & Hardcoded PINs (`1234` / `9999`) *(Likely if Mentor Inspects Code or Tests Wrong PIN)*
- **Where:** `mobile_app/lib/main.dart:376, 1805-1812`; `api_service.dart:150`; `backend/db.py:90, 134-135`; `backend/schema.sql:13-14`.
- **Impact:** Every alert always claims `85%` battery (misleading guards during a dying-battery crisis), and every user shares predictable `'1234'` / `'9999'` PINs stored in plaintext.
- **Simplest fix:** Add `battery_plus` in `pubspec.yaml` to read real device battery before `triggerSos`, hash PINs with `bcrypt`/`argon2` in Supabase, and let users set custom PINs synced into encrypted local storage (`flutter_secure_storage`) for offline checks.

### 6. Open CORS (`allow_origins=["*"]` with `allow_credentials=True`) *(Moderate)*
- **Where:** `backend/main.py:63-69`.
- **Impact:** Any third-party malicious webpage visited by a guard or user can issue cross-origin API calls to trigger/cancel alerts or scrape `/api/v1/sos/active`. (Also violates standard CORS rules when combined with `allow_credentials=True`.)
- **Simplest fix:** Set `allow_origins` to the specific deployed dashboard origin(s) and set `allow_credentials=False` (or restrict carefully once auth cookies/tokens are added).

### 7. Android Cleartext HTTP Enabled (`usesCleartextTraffic="true"`) *(Moderate)*
- **Where:** `mobile_app/android/app/src/main/AndroidManifest.xml:27` and editable URL field in `mobile_app/lib/main.dart:1162-1171`.
- **Impact:** Allows unencrypted `http://` traffic in release builds, exposing GPS, PINs, and audio over campus Wi-Fi if configured with an `http://` URL (including by tampering with the visible URL field, which stays visible even in Duress stealth mode).
- **Simplest fix:** Remove `usesCleartextTraffic="true"` from `main/AndroidManifest.xml` (keep it only in `src/debug/AndroidManifest.xml` for `10.0.2.2` local emulator testing) and hide the URL configuration bar in production/stealth builds.

### 8. Additional Technical Bugs / Edge Cases Found
- **SHA-256 mismatch still saves & deletes local file (`backend/main.py:227-245`, `audio_evidence_service.dart:311-313`):** Even if `hash_verified == False`, the backend returns `status: "saved"` and saves the file, and the mobile app deletes its local copy. Fix: return HTTP `422` or keep the local file and retry if `hash_verified == false`.
- **No retry timer for transient failures while already online (`offline_queue_service.dart:242-255`):** `flushPending()` only auto-runs on connectivity *changes* (`onConnectivityChanged`), app launch, or manual tap. If an upload fails due to a brief server error while Wi-Fi stays connected, it waits until connectivity changes or the user taps `"Retry Sync Now"`. Fix: add a periodic retry backoff timer while `status.hasPending` is true.
- **No unique constraint on `(incident_id, chunk_index)` (`backend/schema.sql:47-55`, `db.py:285-299`):** Re-uploading the same chunk overwrites the `.m4a` file in Storage (`upsert: "true"`) but inserts a duplicate row in `audio_evidence`.
- **Guard phone misses mid-incident Duress escalation (`backend/main.py:267-271`, `emergency_platform_service.dart:3-39`):** Entering `9999` after triggering does not send a follow-up FCM alert to guard phones, and the guard UI doesn't display an `is_duress` badge.
- **Donut geofencing implemented & tested, but bypassed (`backend/main.py:131`):** `min_radius_m=0.0` is passed instead of `15.0`.
- **`API_CONTRACT.md` uses different example coordinates (`26.846723, 80.946211`) than seeded sanctuaries (`26.5123, 80.2329`):** Anyone copying `API_CONTRACT.md`'s curl example against the live backend gets `nearest_haven: null` because those coordinates are ~79 km away!

---

## 9. How to Change the Campus (Exact Steps)

There are **four places** holding campus coordinates or Safe Havens that must stay in sync (`backend/schema.sql`, `backend/geo_math.py`, `mobile_app/lib/services/local_geo_math.dart`, and `dashboard/index.html`, plus flushing Upstash Redis and the app's cached SQLite):

1. **Update Supabase PostgreSQL seed (`backend/schema.sql:65-72`):**
   - Replace the 6 rows in `INSERT INTO sanctuaries (id, name, type, latitude, longitude, contact_phone, is_active) VALUES ...` with your real campus Safe Havens (using real 24/7 security desks, medical centers, or hostels and real phone numbers for SMS fallback).
   - Run the updated `INSERT ... ON CONFLICT (id) DO UPDATE` query in the **Supabase Dashboard -> SQL Editor**. Also deactivate or delete old `SANC_01`–`SANC_06` rows if you rename the IDs (`UPDATE sanctuaries SET is_active = false WHERE ...;` or `DELETE FROM sanctuaries;`).
2. **Update Python Haversine fallback (`backend/geo_math.py:28-83`) & tests (`backend/tests/test_geo_math.py:9-10`, `test_api.py:36-37`):**
   - Update `STANDARD_SANCTUARIES` in `backend/geo_math.py` to match the exact same list so that if Redis/Supabase falls back to Python, distances remain right.
   - Update `CAMPUS_CENTER_LAT` / `CAMPUS_CENTER_LON` in `backend/tests/test_geo_math.py` (and coordinates in `test_api.py` / `test_redis_geo.py`) if keeping the 500 m unit tests passing for your new campus.
3. **Clear and re-seed Upstash Redis GEO:**
   - **Important:** `seed_sanctuaries_redis()` (`backend/redis_geo.py:92`) calls `GEOADD sanctuaries ...` **without deleting old members first**, and `find_nearby_sanctuaries_redis()` (`line 125`) only auto-seeds when `zcard("sanctuaries") == 0`!
   - Therefore, after updating Supabase, open the Upstash Redis CLI / Console and run `DEL sanctuaries`, then **restart** the FastAPI server (`lifespan()` in `backend/main.py:40-41` will fetch active rows from Supabase and call `GEOADD` in `(longitude, latitude, id)` order!).
4. **Update the mobile app's offline seed (`mobile_app/lib/services/local_geo_math.dart:70-119`):**
   - Update `LocalGeoMath.defaultSeedSanctuaries` with the new coordinates and phone numbers (and update `CachedSanctuary.defaultSmsGatewayNumber` on `line 6` to a real campus control room number).
   - Note: An already-installed app caches sanctuaries in SQLite `cached_sanctuaries`; launching the app online or tapping `Test Connection` calls `_syncCachedSanctuaries()` (`main.dart:114-121`), which overwrites matching IDs. If you renamed or removed old `SANC_0x` IDs, uninstall/reinstall the app (or clear app storage) on test phones so stale SQLite rows don't remain!
5. **Update the Guard Dashboard center coordinates (`dashboard/index.html:159`):**
   - Change `const CAMPUS_CENTER = [26.5123, 80.2329];` to `[<your_lat>, <your_lon>]` so Leaflet opens centered on your campus.
   - *(Optional cleanup: update `CAMPUS_LAT` / `CAMPUS_LON` in `backend/.env` for documentation consistency, even though Python doesn't read them.)*

---

## 10. Two-Phone Live Demo Guide

### Setup Checklist (Do 5 Minutes Before Presenting)
- **Laptop:**
  - Wake the Render backend *before* sharing your screen by visiting `https://asap-campus-sos.onrender.com/health` (if Render free tier was sleeping, wait until it responds with `{"status":"ASAP backend alive"}` — observed today to take >20s on first hit and succeed within 65s).
  - Open `https://asap-campus-sos.onrender.com/dashboard` in a browser tab. Confirm `"Live • <time>"` green dot in the top-right and 6 green Safe Haven dots on the map (`dashboard/index.html:472-473`). (Zoom/pan map onto your test GPS area if testing with real campus coordinates vs GPS spoof!)
  - *(Note on GPS coordinates: If you are not physically within 500 m of `26.5123, 80.2329`, the nearest haven card will say `"No Safe Haven within 500m"` unless you temporarily seed a haven near your demo location or use Android Developer Options -> Mock Location app.)*
- **Phone 1 (Student Phone):**
  - Install ASAP APK, grant **Location (While using app)**, **Microphone**, and **Notifications** permissions ahead of time so OS permission popups don't interrupt your stopwatch!
  - Stay in **Student Mode**, check URL is `https://asap-campus-sos.onrender.com`, tap **Test Connection** -> confirm green `"ASAP backend alive"`.
- **Phone 2 (Guard / Safe Haven Phone):**
  - Install ASAP APK, grant **Notifications** permission, switch to **Guard / Haven Mode** (`mobile_app/lib/main.dart:734`).
  - If a yellow banner `"Allow Full-Screen Lock Display"` appears (`line 910`), tap it and enable the permission in Android Settings!
  - Tap **Sync FCM** -> wait until green cloud icon reads `"FCM Ready • GRD_01 (...)"` (`line 223`).
  - Turn Alarm volume up (can set Ringer volume to **Silent/Mute** to prove `STREAM_ALARM` bypasses silent mode!). Lock Phone 2's screen and place it visibly beside the laptop.
- **Stopwatch:** Ready on your watch/second phone to measure **trigger-to-alarm latency** (start when the student countdown hits `0` / spinner starts, stop when Phone 2's screen lights up and alarm sounds).

### Step-by-Step Script (~3 Minutes Total)

| Step & Duration | What to Tap / Do | What Audience Sees (Phone 1, Phone 2, Dashboard) |
| :--- | :--- | :--- |
| **1. Quick Intro & Health Check (15s)** | Show Phone 1 (`Student Mode`), Phone 2 (`Guard / Haven Mode`, screen locked & muted), and Laptop Dashboard (`0 Active Alerts`). | Green `Live` dot on dashboard; green `ASAP backend alive` pill on Phone 1. |
| **2. Trigger + Cancel Protection (20s)** | On Phone 1, tap **`TRIGGER SOS`**. Let it count `5 -> 4 -> 3`, then drag **`SLIDE RIGHT TO CANCEL SOS >>>`** all the way right. | Phone vibrates silently; slider aborts back to Idle with green `"SOS cancelled safely before alert was sent."` snackbar. Zero noise on Dashboard or Phone 2. |
| **3. Real SOS + Stopwatch Timing (25s)** | Tap **`TRIGGER SOS`** again. Wait 5s. **Start stopwatch right as `"Locking GPS & Alerting Campus Security..."` appears** (or when Phone 1 switches to `SOS ACTIVE`, to isolate network+FCM latency from GPS acquisition). | **Phone 1:** Shows `SOS ACTIVE`, incident ID, GPS, closest Safe Haven (if within 500 m), and Visual OTP card (e.g., `AMBER FALCON`).<br>**Phone 2:** Screen wakes over lock screen and blasts `STREAM_ALARM` even on Silent! **Stop stopwatch.**<br>**Dashboard:** Within 3s, pulsing red marker + incident card appear. |
| **4. Visual OTP & Audio Clip #1 (35s)** | Tap Visual OTP card on Phone 1 to open full-screen beacon (`AMBER FALCON`). On Phone 2, hold both screens side-by-side to show matching color + words, then tap **`Acknowledge & Silence`**. Wait for Phone 1's mic timer to hit `30s -> Clip #2` (usually takes ~20s remaining). | Matching full-screen color & 2-word code on both phones. Alarm stops cleanly on Phone 2. On Dashboard, `"Recording initial 30s audio clip..."` turns into **`Clip #1`** with **`SHA-256 Verified ✓`**; click Play to hear your live voice! |
| **5. Silent Duress PIN `9999` (30s)** | Close full-screen OTP on Phone 1. Tap **`Deactivate SOS (Enter PIN)`**, type **`9999`**, tap **Confirm**. Speak a sentence near Phone 1 for 5–10s. | **Phone 1:** Snaps back to normal-looking Idle screen with green **`"Alert Cancelled — System Normal"`**!<br>**Dashboard:** Within 3s, the card flashes bright red **`CODE RED — DURESS PIN TRIGGERED`**. Clip #2 finishes & uploads while Phone 1 looks idle! |
| **6. Clean Reset / Real Cancel `1234` (15s)** | Press and hold the top-right **`STU_101 — Student`** pill on Phone 1 for **2 seconds** until `"Dev Escape Hatch: Background recording stopped"` appears. Then trigger a quick 2nd SOS (or pre-resolved one) and enter **`1234`** if you want to show clean `RESOLVED` removal from Dashboard. | Mic stops cleanly. Entering `1234` on an active SOS resolves it and clears the Dashboard back to `🟢 Campus All Clear`. |
| **7. Offline Queue + SMS Fallback (30s)** | Turn **Airplane Mode ON** on Phone 1. Tap **`TRIGGER SOS`**, wait 5s, let mic record for **5 seconds** (`≥2s` so Clip #1 queues), point out amber **`Offline Queue: 1 SOS...`** banner and **`Send Offline SOS via SMS`** button (tap it to show pre-filled SMS body `ASAP_SOS\|STU_101\|...` without actually needing cellular signal). Turn **Airplane Mode OFF**. | Local Haversine Safe Haven routing works offline; SQLite holds SOS + audio; turning Airplane Mode OFF triggers `Connectivity` listener to auto-flush SOS + `.m4a` clip to Dashboard! Finish by entering `1234` **only after** it syncs back online (`INC_...`) so it resolves cleanly. |

### Most Likely Ways the Demo Could Fail & Quick Fixes
1. **Render backend is asleep (10s timeout triggers `QUEUED_OFFLINE` while online):**
   - *Fix:* Always hit `/health` in your browser 1 minute before starting. If it happens live, wait 30s and tap **Test Connection** — it flushes the queued alert automatically!
2. **Phone 1 is not within 500 m of `26.5123, 80.2329`, so it says `"No Safe Haven within 500m"`:**
   - *Fix:* Either use a Mock Location GPS app on Phone 1 set to `26.5123, 80.2329`, or re-seed Supabase + Redis + `local_geo_math.dart` to your actual room coordinates before the demo.
3. **Phone 2 rings in hand or fails to wake lock screen:**
   - *Fix:* Verify **Sync FCM** was tapped *after* the latest install, **Notifications** + **Allow Full-Screen Lock Display** are both ON in Android Settings, and Phone 2's **Alarm volume** slider isn't at `0`. (If campus Wi-Fi blocks FCM ports `5228–5230`, switch both phones to mobile data/hotspot!)
4. **Microphone fails on emulator or Android:**
   - *Fix:* Grant mic permission beforehand; on an Android Emulator, enable Virtual Microphone in Extended Controls.
5. **You enter `1234` while offline after ≥2s recording (hits the offline-cancel bug):**
   - *Fix:* During Step 7, don't enter `1234` while still in Airplane Mode — turn Airplane Mode OFF first, wait 3s for `"Back online! Synced SOS (INC_...) & evidence"`, and *then* enter `1234`!

---

## 11. Numbers You Can Safely Quote (with Source Files)

| Metric / Constant | Exact Value | Source File & Line |
| :--- | :--- | :--- |
| **FastAPI Routes / API Endpoints** | **8 total routes**: **6** `/api/v1/...` endpoints (`fcm-token`, `trigger`, `audio`, `cancel`, `active`, `sanctuaries`) + **1** `/health` + **1** `/dashboard` | `backend/main.py:92-306` |
| **Automated Tests Passing Today** | **30 total**: **21** backend `pytest` tests (`12` API + `4` geo math + `5` Redis GEO, run in `0.38s` with `ASAP_USE_LOCAL_MOCK=1`) + **9** Flutter tests (`widget_test.dart`, `0` analyzer issues) | `backend/tests/test_*.py`; `mobile_app/test/widget_test.dart` |
| **Database Tables & Storage Bucket** | **4** PostgreSQL tables (`users`, `sanctuaries`, `incidents`, `audio_evidence`) + **1** Storage bucket (`sos-audio`) + **3** SQLite tables (`cached_sanctuaries`, `pending_sos`, `pending_audio`) | `backend/schema.sql:7-55`; `backend/db.py:15`; `mobile_app/lib/services/offline_queue_service.dart:68-103` |
| **Seeded Safe Havens** | **6** sanctuaries (`SANC_01` to `SANC_06`) | `backend/schema.sql:65-72`; `backend/geo_math.py:28-83`; `local_geo_math.dart:70-119` |
| **Safe Haven Search Radius** | **`500.0` meters** (`500 m`) | `backend/main.py:130`; `backend/redis_geo.py:102`; `local_geo_math.dart:148` |
| **Donut Geofence Constant (Implemented, Unused in API)** | **`15.0` meters** in tests/helpers, **`0.0` meters** passed by `main.py` | `backend/tests/test_geo_math.py:82`; `backend/main.py:131` |
| **Countdown Window & Cancel Drag Threshold** | **`5` seconds** (`1s` haptic ticks) and **`0.85` (85%)** slider drag threshold | `mobile_app/lib/main.dart:68, 282, 1367` |
| **Visual OTP Combinations** | **7** hex colors × **64** word pairs (`8` adjectives × `8` nouns) | `backend/main.py:72-84` |
| **Audio Chunk Duration & Min Stop Length** | **`30` seconds** per chunk; clips `< 2` seconds discarded on stop | `mobile_app/lib/services/audio_evidence_service.dart:54-55` |
| **Audio Format, Bitrate & Sample Rate** | **AAC-LC (`.m4a` / `audio/mp4`)**, **`64,000` bps (`64 kbps`)**, **`44,100` Hz**, **`1` channel (mono)** | `mobile_app/lib/services/audio_evidence_service.dart:168-173` |
| **SHA-256 Digest Length** | **64** hexadecimal characters (256 bits) | `mobile_app/test/widget_test.dart:111`; `API_CONTRACT.md:47` |
| **Dashboard Polling Interval** | **`3,000` ms (`3` seconds)**, with **`4,000` ms** poll fetch timeout & **`5,000` ms** sanctuary fetch timeout | `dashboard/index.html:160, 234, 467` |
| **Mobile HTTP Timeouts** | Health: **`5s`**, Sanctuaries: **`6s`**, Cancel / FCM Register: **`8s`**, SOS Trigger: **`10s`**, Audio Upload: **`20s`**, Firebase init: **`5s`** | `api_service.dart:130, 171, 212, 248, 287, 310`; `fcm_client_service.dart:20` |
| **GPS Timeout & Redis Timeout** | GPS high-accuracy timeout: **`10s`** (then last-known fallback); Redis socket/connect timeout: **`3s`** | `location_service.dart:34-39`; `backend/redis_geo.py:60-61` |
| **Android WakeLock & Alarm Constants** | Service WakeLock cap: **`4` hours**; Screen WakeLock: **`10` seconds**; Alarm dedup window: **`5` seconds**; Dev stealth-exit hold: **`2` seconds** | `AsapForegroundService.kt:125`; `AsapAlarmHelper.kt:26, 94`; `mobile_app/lib/main.dart:476` |
| **Benchmark Library Distance (from Campus Center)** | **`116.4` m** (`26.5123, 80.2329` -> `26.5132, 80.2335`) | `backend/tests/test_redis_geo.py:25`; `mobile_app/lib/main.dart:587` |

---

## 12. Top 15 Questions a Mentor Might Ask (with Honest Code-Based Answers)

1. **What if the victim's phone dies completely (0% battery) or is smashed?**
   Once an SOS has been sent (`POST /api/v1/sos/trigger`), the incident, last GPS coordinates, Visual OTP, matched Safe Haven, and every *already-uploaded* 30s audio clip live safely on Supabase and the Guard Dashboard (`backend/db.py:184-301`). However, any currently recording chunk that hasn't hit the 30s rotation mark is lost if power cuts abruptly, and there is no live GPS stream or real battery-warning alert yet (`battery_level` is hardcoded to `85`, `api_service.dart:150`).

2. **What if the nearest Safe Haven doesn't respond?**
   Today, the backend sends the high-priority FCM wake push to **every** registered `guard` and `sanctuary_hub` token (`backend/db.py:145-181`), and the incident stays on the central Guard Dashboard (`dashboard/index.html`) until resolved with a real PIN. However, there is currently no automated escalation timer (e.g., if unacknowledged for 30s, call backup/112) and no "Acknowledge" button on the web dashboard (`index.html`).

3. **How do you prevent false alarms / accidental pocket triggers?**
   Two ways: first, tapping `TRIGGER SOS` starts a silent 5-second haptic countdown instead of sending immediately; second, cancelling requires dragging a slider **`≥ 85%`** across the screen rather than tapping a button (`mobile_app/lib/main.dart:271-298, 1364-1378`). What we *haven't* added yet is user authentication or rate-limiting to stop deliberate spam.

4. **Can an attacker abuse this API?**
   Yes — right now there is **no authentication** on any route (`backend/main.py:97-296`), CORS allows `*` (`lines 63-69`), PINs default to `1234`/`9999`, and `sos-audio` is a public bucket. An attacker with the URL could flood fake SOS alerts, scrape active victim coordinates and audio from `/api/v1/sos/active`, or register as a guard. Locking routes behind JWT auth, private storage signed URLs, and rate limiting is our top security priority before any pilot.

5. **Why this tech stack (Flutter + Kotlin, FastAPI, Upstash Redis GEO, Supabase, FCM, Leaflet)?**
   - **Flutter + Kotlin:** One Dart UI codebase for fast iteration, while dropping down to ~470 lines of native Kotlin (`AsapAlarmHelper.kt`, `AsapForegroundService.kt`, `AsapFirebaseMessagingService.kt`, `MainActivity.kt`) gives us direct OS control over `STREAM_ALARM`, `WakeLock`, and lock-screen wakeups even when Flutter is terminated.
   - **FastAPI:** Async-friendly Python with automatic Pydantic schema validation (`schemas.py`) and built-in static serving of `dashboard/index.html` on one free-tier Render instance.
   - **Upstash Redis GEO + Python Haversine fallback:** Sub-10ms geospatial radius queries (`GEOSEARCH`) over serverless TLS Redis, with zero downtime if Redis drops because `geo_math.py` computes the exact same Haversine formula locally.
   - **Supabase + FCM + Leaflet:** Managed PostgreSQL + file storage in one service, reliable Android background wakeups via Google's FCM, and zero-build-step Leaflet map rendering in a single HTML file.

6. **Why did you choose 500 m radius and "Asymmetric Routing" instead of alerting nearby students?**
   Broadcasting to unvetted nearby students creates crowd chaos and ambush/bystander risks (`PROJECT_PLAN.md:12-16`). Routing the student asymmetrically toward fixed, lit, 24/7 staffed Safe Havens within 500 m (a short walk/run `(inferred)`) ensures verified help meets them partway. In code, `db.get_responder_fcm_tokens()` (`backend/db.py:160`) explicitly excludes `role == 'student'`.

7. **How does the guard phone wake up if the app is completely killed and the phone is on Silent?**
   The backend sends a **data-only** (`notification` key omitted, `priority="high"`) FCM push (`backend/fcm_service.py:204-218`). Unlike regular notification pushes that Android suppresses or drops straight to the tray when an app is closed, data-only high-priority messages wake `AsapFirebaseMessagingService.kt:9-26` directly in Kotlin, which acquires a 10s screen WakeLock, creates a `CATEGORY_ALARM` full-screen intent notification (`setBypassDnd(true)`), and loops sound on `AudioManager.STREAM_ALARM` (`AsapAlarmHelper.kt:91-265`).

8. **Why does Visual OTP use a color + 2 words instead of a 6-digit number?**
   At 10 meters in low light or stress, 6-digit numbers are hard to read off a small phone screen. A full-screen high-contrast color (`FullScreenVisualOtpScreen`) paired with large two-word phonetic text (`AMBER FALCON`, `fontSize: 52`) lets a guard visually confirm the right person across a hallway or courtyard in under a second (`mobile_app/lib/main.dart:1673-1763`).

9. **Can an attacker guess the Visual OTP or pretend to be the student?**
   With 7 colors × 64 word pairs (`backend/main.py:72-84`), an attacker near the scene could see the student's screen if it's held up or guess 1 of 64. The Visual OTP is not meant as a cryptographic secret — it is a *visual handshake* linking the live dashboard/guard alert (`INC_...` + student ID) to the physical person holding that glowing screen (`mobile_app/lib/main.dart:1051`).

10. **What happens if the attacker forces the student to kill the app after entering the Duress PIN?**
    Honest answer: if the attacker merely sees `"Alert Cancelled — System Normal"` and locks or pockets the phone, `AsapForegroundService` keeps the process alive and audio keeps recording (`mobile_app/lib/main.dart:557-568`). **However**, if the attacker swipes the app out of Android's Recents list or powers off the phone, the Dart `AudioEvidenceService` stops because recording currently lives in Flutter rather than inside native Kotlin (`AsapForegroundService.kt`).

11. **Does the SHA-256 check make audio clips admissible in court / tamper-proof?**
    Not by itself. Right now, SHA-256 proves **transport integrity** (the bytes stored in Supabase match the hash the client sent over HTTP, `backend/main.py:227-228`). For true forensic chain-of-custody, we would need hardware-backed device signing (Android Keystore / Play Integrity), server-assigned timestamps on signed chunks, hash-chaining chunk *N* to chunk *N-1*, and rejecting/retaining failed hashes instead of returning `"saved"` (`main.py:239-245`).

12. **Why `AudioEncoder.aacLc` at 64 kbps mono in 30s chunks instead of real-time audio streaming?**
    Real-time WebRTC/WebSocket audio drops frames on patchy campus cellular networks and leaves nothing recoverable in dead zones. Writing self-contained `.m4a` files (AAC-LC, `64 kbps`, `44.1 kHz` mono — roughly ~240 KB per 30s clip, `(inferred)` from `64,000 bps × 30s / 8`) lets each clip be hashed cleanly, queued in SQLite when offline, uploaded safely over standard HTTP `multipart/form-data`, and played natively in any browser `<audio>` tag (`dashboard/index.html:424-429`).

13. **What happens if the student enters an offline dead zone *during* an SOS?**
    If the SOS already started online, its `incident_id` (`INC_...`) is passed to `AudioEvidenceService`. Any 30s clip that fails to upload (`catch` block in `audio_evidence_service.dart:314-326`) is automatically saved into SQLite `pending_audio` with that `incident_id` and uploads once connectivity changes back online (`offline_queue_service.dart:242-361`). If the SOS started *while offline*, both the trigger (`pending_sos`) and clips (`pending_audio`) queue in SQLite and sync in order (`trigger` first, then `audio`).

14. **How do you prevent the 3-second dashboard poll from cutting off audio playback while a guard is listening?**
    `dashboard/index.html:184-185, 400-405` keeps a `Set` called `renderedAudioKeys` (`"<incident_id>::<chunk_index>"`). On each 3s poll, `syncAudioClips()` skips clips already in `renderedAudioKeys` instead of rebuilding the card's HTML, so active `<audio>` elements stay mounted and play uninterrupted (unless `is_duress` flips dynamically, which intentionally rebuilds the card once to show the red banner, `lines 514-519`).

15. **What is the difference between `PROJECT_PLAN.md` and what is actually built?**
    `PROJECT_PLAN.md` was our ideal full-system blueprint ("SAFE") including hardware BLE key fobs, 4x power-button triggers, AES-256 local encryption, WebSockets, PostGIS, Twilio inbound SMS webhooks, and 112/ERSS webhooks. For the working MVP (`Project ASAP`), we focused on proving the core loop end-to-end: 5s countdown, Redis GEO + Haversine 500 m routing, Visual OTP, Duress PIN, 30s SHA-256 `.m4a` evidence, offline SQLite + SMS composer, native Kotlin lock-screen FCM alarm, and the live Leaflet dashboard.

---

## 13. Glossary

- **API Endpoint:** A specific web address (URL + HTTP method like `GET` or `POST`) where an app sends or fetches data — *Example: `POST /api/v1/sos/trigger`.*
- **Base64:** A way to encode binary or structured text (like JSON keys) into safe plain ASCII characters for environment variables — *Example: storing Firebase JSON cleanly on Render (`backend/fcm_service.py:58-61`).*
- **CORS (Cross-Origin Resource Sharing):** Browser security rules controlling which websites are allowed to call a backend API — *Example: `allow_origins=["*"]` in `backend/main.py:65` lets any site call it.*
- **Cleartext Traffic:** Unencrypted `http://` network requests (as opposed to encrypted `https://`) — *Example: allowed on Android via `usesCleartextTraffic="true"` (`AndroidManifest.xml:27`).*
- **Cold Start:** The startup delay when a sleeping free-tier cloud server wakes up after inactivity — *Example: Render free tier timing out at 20s on the first `/health` ping before succeeding within 65s.*
- **Data-only FCM Push:** A Firebase message carrying only a `data` dictionary (no `notification` banner), letting our own Kotlin code run even when the app is closed — *Example: waking a guard's phone via `AsapFirebaseMessagingService.kt`.*
- **Donut Geofence:** A ring-shaped search area with both an inner and outer radius (`min_radius_m` to `max_radius_m`) to avoid matching the spot you're already inside — *Example: `15 m` to `500 m` in `backend/geo_math.py:90, 95` (currently disabled by `min_radius_m=0.0` in `main.py:131`).*
- **DPDP Act (Digital Personal Data Protection Act, 2023):** India's data privacy law governing consent, purpose limitation, storage retention, and protection of personal data — *Example: requiring protection for student GPS and voice files.*
- **Duress PIN:** A decoy PIN (`9999`) that pretends to cancel an emergency on screen while secretly keeping recording and alerts active — *Example: returning `"FAKE_CANCEL_CONTINUE_SILENTLY"` in `backend/main.py:270`.*
- **FastAPI:** A modern Python web framework that validates JSON automatically and serves API routes quickly — *Example: powers `backend/main.py` via Uvicorn.*
- **FCM (Firebase Cloud Messaging):** Google's push messaging infrastructure for sending instant alerts to Android devices — *Example: delivering `ASAP_SOS` payloads to `GRD_01`.*
- **FID (Firebase Installation ID):** A unique per-app-install identifier returned by newer Firebase Messaging APIs (`messaging.register()`) alongside classic FCM registration tokens — *Example: checked in `backend/fcm_service.py:197-209`.*
- **Foreground Service:** An Android service allowed to keep running in the background while displaying a persistent notification — *Example: `AsapForegroundService.kt`.*
- **`FullScreenIntent`:** An Android notification permission allowing urgent alarms/calls to pop open full-screen over a locked screen — *Example: `setFullScreenIntent(fullScreenPendingIntent, true)` in `AsapAlarmHelper.kt:140`.*
- **Haversine Formula:** A math formula calculating straight-line distance in meters between two `(latitude, longitude)` points on a sphere — *Example: `backend/geo_math.py:8-24`.*
- **JSON (JavaScript Object Notation):** Human-readable text format for structured objects and arrays — *Example: `{"status": "ASAP backend alive"}`.*
- **Leaflet.js:** A lightweight JavaScript map library used to render interactive pins over OpenStreetMap tiles — *Example: the dark campus map in `dashboard/index.html:167`.*
- **MethodChannel:** Flutter's bridge for calling native Kotlin/Android functions from Dart code (and vice versa) — *Example: `com.asap.mobile_app/emergency` in `MainActivity.kt:44`.*
- **Multipart Form Data (`multipart/form-data`):** An HTTP upload format that bundles a binary file together with text form fields in one request — *Example: uploading `.m4a` audio + `sha256_hash` (`backend/main.py:213-219`).*
- **Polling:** Checking an API repeatedly on a timer to simulate live updates — *Example: `setInterval(pollActiveIncidents, 3000)` in `dashboard/index.html:542`.*
- **PostgreSQL:** A powerful relational SQL database storing structured rows and relationships — *Example: Supabase's underlying database storing `users`, `incidents`, and `audio_evidence`.*
- **Pydantic:** A Python library FastAPI uses to check that incoming/outgoing JSON fields have the right types and ranges — *Example: `SOSTriggerRequest` in `backend/schemas.py:13-19`.*
- **Redis GEO:** An in-memory geospatial data structure inside Redis (`GEOADD`, `GEOSEARCH`) for millisecond radius lookups — *Example: `backend/redis_geo.py:92, 130`.*
- **Safe Haven (Sanctuary):** A verified, staffed 24/7 campus location (library desk, health center, security gate) that a student is routed toward — *Example: `SANC_01` (`24/7 Library Desk`) in `backend/schema.sql:67`.*
- **SHA-256:** A cryptographic hash function turning any file into a unique 64-character hex fingerprint — *Example: verifying audio upload integrity in `backend/main.py:227-228`.*
- **SQLite:** An embedded single-file SQL database built into mobile devices for offline storage — *Example: `asap_offline.db` managed by `offline_queue_service.dart`.*
- **`STREAM_ALARM`:** Android's alarm audio stream, separate from ringer/media volume so emergency sirens ring even on Silent — *Example: `AudioManager.STREAM_ALARM` in `AsapAlarmHelper.kt:232, 248`.*
- **Supabase:** A cloud platform bundling a hosted PostgreSQL database, REST API, and file Storage buckets — *Example: storing `incidents` rows and `.m4a` clips in `sos-audio`.*
- **Visual OTP:** A bright color + two-word visual code shared on student and responder screens for quick 10-meter identity matching — *Example: `#FFBF00` / `AMBER FALCON`.*
- **WakeLock:** An Android power lock preventing the CPU or display from sleeping during critical work — *Example: `ASAP::CampusServiceWakeLock` (4h CPU lock) and `ASAP::EmergencyScreenWakeLock` (10s screen lock).*
