# Project ASAP — Campus SOS Network

**Project ASAP** is an Android-first campus personal safety MVP engineered around sub-second **Asymmetric Routing** to verified 24/7 Safe Havens, tamper-evident `.m4a` SHA-256 audio forensics, silent **Duress PIN** protection, high-priority Firebase Cloud Messaging (**FCM**) lock-screen responder wakeups, and dead-zone **SQLite Store-and-Forward + SMS fallback**.

---

## Architecture Overview

| Layer | Technology | Role |
| :--- | :--- | :--- |
| **Mobile App** | Flutter (Android), Kotlin (`AsapForegroundService`, `AsapAlarmHelper`, `AsapFirebaseMessagingService`), SQLite (`sqflite`) | 5s haptic countdown, slide-to-cancel, rolling 30s `.m4a` SHA-256 chunks, Duress stealth mode, offline Haversine routing, SQLite queue + `sms:` composer, Full-Screen Visual OTP, Guard lock-screen alarm |
| **Backend API** | FastAPI + Uvicorn (`backend/main.py`) | Incident lifecycle, Redis GEO Safe Haven matching, SHA-256 audio verification, FCM push dispatch, and static serving of `/dashboard` |
| **Geospatial Cache** | Upstash Redis GEO (`rediss://`) + in-process Haversine fallback | Sub-10ms nearest Safe Haven lookup within 500 m (`SANC_01`–`SANC_06`) |
| **Database & Storage** | Supabase PostgreSQL + private `sos-audio` Storage bucket | Persistent incidents, users, sanctuaries, object paths + 10-minute signed audio URLs, and responder FCM tokens |
| **Responder Alerts** | Firebase Admin SDK (data-only high-priority Android FCM) | Wakes locked, backgrounded, or silent guard phones via `SCREEN_BRIGHT_WAKE_LOCK \| ACQUIRE_CAUSES_WAKEUP` + `STREAM_ALARM` |
| **Guard Portal** | Single-file dark-mode **Leaflet.js** web dashboard (`web/console/index.html`) | Auto-polls `/api/v1/sos/active` every 3s, displays live Safe Haven pins, flashing `CODE RED — DURESS` banners, Visual OTP badges, and uninterrupted inline `.m4a` audio playback |

---

## Repository Structure

```text
safe/
├── API_CONTRACT.md           # Authoritative REST schemas & auth contract
├── render.yaml               # Render.com Blueprint config for FastAPI + /dashboard
├── Procfile                  # Process command for PaaS web hosting
├── backend/
│   ├── main.py               # FastAPI routes & Guard Dashboard mount (/dashboard)
│   ├── auth.py               # Argon2id hashing, HS256 JWT auth, login rate limiter
│   ├── db.py                 # Supabase client + isolated in-memory test fallback
│   ├── redis_geo.py          # Upstash Redis GEO + Haversine fallback
│   ├── fcm_service.py        # Firebase Admin SDK push wake (JSON/Base64 or file)
│   ├── env_loader.py         # Loads backend/.env locally or host env vars in cloud
│   ├── schema.sql            # Supabase Postgres tables & sanctuary seed data
│   ├── migrations/           # Idempotent SQL migrations for live Supabase DB
│   ├── scripts/              # Operator provisioning scripts (seed_users.py)
│   ├── requirements.txt      # Python dependencies
│   └── tests/                # Isolated pytest suite
├── apps/
│   ├── student/
│   │   ├── lib/main.dart         # Student SOS UI (with temporary Guard / Haven toggle)
│   │   ├── lib/services/         # audio_evidence_service, location_service,
│   │   │                         # fcm_client_service, offline_queue_service,
│   │   │                         # emergency_platform_service
│   │   └── android/app/src/main/ # AndroidManifest, AsapAlarmHelper, AsapForegroundService,
│   │                             # AsapFirebaseMessagingService, MainActivity
│   └── guard/                    # Guard Flutter app scaffold (ASAP Guard)
├── packages/
│   └── asap_core/                # Shared Dart models, ApiService, and LocalGeoMath
└── web/
    └── console/
        └── index.html            # Live Leaflet.js Security Guard Dashboard
```

---

## Environment Variables (`backend/`)

All cloud integrations gracefully fall back to in-memory local mode if unset, or when `ASAP_USE_LOCAL_MOCK=1` during `pytest`.

| Variable | Required in Prod | Description |
| :--- | :---: | :--- |
| `SUPABASE_URL` | Yes | Your Supabase project URL (`https://<project>.supabase.co`). |
| `SUPABASE_SERVICE_ROLE_KEY` | Yes | Supabase `service_role` key used server-side for DB inserts & `sos-audio` bucket uploads. Never ship this in the Android app. |
| `JWT_SECRET` | Yes | HS256 JWT signing key (**at least 32 characters**). App refuses to start without it outside mock test mode. |
| `ALLOWED_ORIGINS` | Optional | Comma-separated CORS allowlist (defaults to same-origin only when unset). |
| `UPSTASH_REDIS_URL` | Recommended | `rediss://default:<password>@<endpoint>.upstash.io:6379`. Falls back to pure-Python Haversine if unset. |
| `FIREBASE_CREDENTIALS_JSON` | Recommended (Cloud) | Full Firebase Service Account JSON string **or base64-encoded JSON string** (ideal for Render/cloud env vars). |
| `FIREBASE_CREDENTIALS_PATH` | Optional (Local) | Local path to `firebase-service-account.json` (git-ignored) if not using `FIREBASE_CREDENTIALS_JSON`. |
| `ASAP_USE_LOCAL_MOCK` | Tests only | Set to `1` in automated tests to guarantee zero external network calls. |

> **Firebase Android Note:** `apps/student/android/app/google-services.json` is intentionally git-ignored. Place your Firebase Android config there before building the Android APK locally.

---

## Local Quickstart

### 1. Run the Backend & Guard Dashboard
```bash
python3 -m venv backend/venv
source backend/venv/bin/activate
pip install -r backend/requirements.txt

# Run isolated tests
ASAP_USE_LOCAL_MOCK=1 pytest backend/tests -v

# Start local API + Dashboard (http://localhost:8000/dashboard)
uvicorn backend.main:app --reload --host 0.0.0.0 --port 8000
```

### 2. Run / Build the Android App
```bash
cd apps/student
flutter pub get
flutter analyze
flutter test

# Run on connected emulator or USB phone
flutter run

# Build shareable APK
flutter build apk --debug
# Output: apps/student/build/app/outputs/flutter-apk/app-debug.apk
```

* **Default Emulator Backend URL:** `http://10.0.2.2:8000`
* **Cloud Render URL:** `https://<your-service>.onrender.com` (enter in the top URL field and tap **Test Connection**)

---

## Cloud Deploy on Render.com (Free Tier)

1. Push this repository to GitHub (confirm `backend/.env`, `backend/firebase-service-account.json`, and `apps/student/android/app/google-services.json` do **not** appear in `git status`).
2. In the [Render Dashboard](https://dashboard.render.com), click **New + -> Blueprint** and select your repo (`render.yaml` sets `pip install -r backend/requirements.txt` and `uvicorn backend.main:app --host 0.0.0.0 --port $PORT`).
3. Populate `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY`, `JWT_SECRET` (≥ 32 chars), `UPSTASH_REDIS_URL`, and `FIREBASE_CREDENTIALS_JSON`.
4. Open `https://<your-app>.onrender.com/health` and `https://<your-app>.onrender.com/dashboard`.

---

## Provisioning Users & Live Demo Flow

Users (`ADM_01`, `GRD_01`–`GRD_03`, `STU_101`, `STU_102`) are provisioned via `python -m backend.scripts.seed_users` after running `backend/migrations/001_auth.sql` and `backend/migrations/002_private_audio.sql` in Supabase (and switching the `sos-audio` bucket to private after deploying). Credentials and student PINs come from `SEED_*` environment variables (or are randomly generated once when omitted) and are stored as Argon2id hashes.

1. **Setup (10s):** Open `https://<your-app>.onrender.com/dashboard` (or `http://localhost:8000/dashboard`) and sign in with a provisioned guard or admin account (console session token stays in memory only).
2. **Trigger & Asymmetric Routing (20s):** Trigger SOS, show the 5-second haptic countdown + **Slide to Cancel**, let it reach `0`, and point out the instant Safe Haven route (**24/7 Library Desk — ~116 m**) and **Full-Screen Visual OTP** (e.g., `AMBER FALCON`).
3. **Visual OTP & Guard Dashboard Live Sync (20s):** Expand the Visual OTP card full-screen for guard verification at 10 meters; match with the pulsing red pin and badge on the Guard Dashboard.
4. **Silent Duress PIN + Private Audio Forensics (30s):** Enter the student's provisioned **Duress PIN** on Deactivate / PIN. Show the phone faking *"Alert Cancelled — System Normal"* while the Guard Dashboard flashes **`CODE RED — DURESS`** and rolling 30s `.m4a` clips continue uploading with `SHA-256 Verified ✓` played via short-lived 10-minute signed URLs. Enter the student's **Real PIN** on a normal SOS to resolve it cleanly.
5. **Offline Dead-Zone Resilience (30s):** Enable **Airplane Mode**, trigger SOS, let audio clips queue in SQLite, point out local Haversine Safe Haven routing + amber **`Offline Queue`** banner + **Send Offline SOS via SMS**, then turn Airplane Mode **OFF** and let queued items flush.
