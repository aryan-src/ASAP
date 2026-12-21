# Project ASAP — Campus SOS Network

**Project ASAP** is an Android-first campus personal safety MVP engineered around sub-second **Asymmetric Routing** to verified 24/7 Safe Havens, tamper-evident `.m4a` SHA-256 audio forensics, silent **Duress PIN** protection, high-priority Firebase Cloud Messaging (**FCM**) lock-screen responder wakeups, and dead-zone **SQLite Store-and-Forward + SMS fallback**. 

---

## Architecture Overview

| Layer | Technology | Role |
| :--- | :--- | :--- |
| **Mobile Apps** | Flutter (Android), Kotlin (`AsapForegroundService`, `GuardAlarmForegroundService`, `AsapGuardMessagingService`), SQLite (`sqflite`) | **Student app (`apps/student`)**: 5s countdown, hidden PIN cancel & Duress stealth mode, rolling 30s `.m4a` SHA-256 chunks, offline Haversine routing, SQLite queue + `sms:` composer, Full-Screen Visual OTP.<br>**Guard app (`apps/guard`)**: responder login, locked-screen `STREAM_ALARM` wakeup via FCM, setup checks, live incident map, signed-URL audio playback, and lifecycle controls |
| **Backend API** | FastAPI + Uvicorn (`backend/main.py`) | Incident lifecycle, per-campus Redis GEO Safe Haven matching, SHA-256 audio verification, scoped FCM push dispatch, and static serving of `/dashboard` |
| **Geospatial Cache** | Upstash Redis GEO (`sanctuaries:<campus_id>`) + per-campus Haversine fallback | Sub-10ms nearest Safe Haven lookup scoped by campus radius (`radius_m` / `min_radius_m`) |
| **Database & Storage** | Supabase PostgreSQL + private `sos-audio` Storage bucket | Persistent campuses, incidents, users, sanctuaries, object paths + 10-minute signed audio URLs, and responder FCM tokens |
| **Responder Alerts** | Firebase Admin SDK (data-only high-priority Android FCM) | Wakes locked, backgrounded, or silent guard phones of the incident's campus via `SCREEN_BRIGHT_WAKE_LOCK \| ACQUIRE_CAUSES_WAKEUP` + `STREAM_ALARM` |
| **Guard Portal** | Single-file dark-mode **Leaflet.js** web dashboard (`web/console/index.html`) | Centers map dynamically from `/api/v1/campus/config`, auto-polls `/api/v1/sos/active` every 3s, displays flashing `CODE RED — DURESS` banners, Visual OTP badges, and uninterrupted inline `.m4a` audio playback |

---

## Repository Structure

```text
safe/
├── API_CONTRACT.md           # Authoritative REST schemas & auth contract
├── CONTRIBUTING.md           # Contributor setup, testing, Firebase & security rules
├── render.yaml               # Render.com Blueprint config for FastAPI + /dashboard
├── Procfile                  # Process command for PaaS web hosting
├── backend/
│   ├── main.py               # FastAPI routes & Guard Dashboard mount (/dashboard)
│   ├── auth.py               # Argon2id hashing, HS256 JWT auth (with campus_id), rate limiter
│   ├── db.py                 # Supabase client + synthetic mock-only fixture store
│   ├── redis_geo.py          # Per-campus Upstash Redis GEO + Haversine fallback
│   ├── geo_math.py           # Pure-Python Haversine Safe Haven fallback
│   ├── fcm_service.py        # Firebase Admin SDK push wake (JSON/Base64 or file)
│   ├── observability.py      # Sentry SDK integration with strict PII scrubbing
│   ├── schemas.py            # Pydantic request/response models
│   ├── env_loader.py         # Loads backend/.env locally or host env vars in cloud
│   ├── schema.sql            # Supabase Postgres schema (campuses, users, sanctuaries, incidents, incident_events, audio_evidence)
│   ├── data/campuses/        # Campus & Safe Haven JSON source files (demo.json, lpu.json, pw_lko_demo.example.json)
│   ├── migrations/           # Idempotent SQL migrations (001_auth .. 005_lifecycle)
│   ├── scripts/              # Module scripts (seed_campus, seed_users, sentry_check)
│   ├── requirements.txt      # Python dependencies
│   └── tests/                # Isolated pytest suite
├── apps/
│   ├── student/
│   │   ├── lib/main.dart         # Student SOS UI (countdown, stealth duress, offline queue)
│   │   ├── lib/screens/          # Student login screen (login_screen.dart)
│   │   ├── lib/services/         # audio_evidence_service, auth_session_service,
│   │   │                         # device_status_service, emergency_platform_service,
│   │   │                         # fcm_client_service, location_service, offline_queue_service
│   │   └── android/app/src/main/ # AndroidManifest, AsapForegroundService,
│   │                             # AsapAlarmHelper, AsapFirebaseMessagingService, MainActivity
│   └── guard/
│       ├── lib/main.dart         # ASAP Guard responder app entry point
│       ├── lib/screens/          # guard_login_screen, guard_setup_check_screen,
│       │                         # guard_incidents_screen, guard_incident_detail_screen,
│       │                         # guard_alarm_screen
│       ├── lib/services/         # guard_app_controller, guard_alarm_platform,
│       │                         # guard_fcm_service, guard_incident_poller,
│       │                         # guard_audio_controller, guard_session_service
│       └── android/app/src/main/ # AndroidManifest, GuardAlarmForegroundService,
│                                 # AsapGuardMessagingService, MainActivity
├── packages/
│   └── asap_core/                # Shared Dart models, ApiService, and LocalGeoMath
└── web/
    └── console/
        └── index.html            # Live Leaflet.js Security Guard Dashboard
```

---

## Environment Variables (`backend/`)

All cloud integrations run cleanly against synthetic in-memory fixtures ONLY when `ASAP_USE_LOCAL_MOCK=1` is set (for automated `pytest` runs). In real mode, campuses must be seeded via `seed_campus` before endpoints serve campus data.

| Variable | Required in Prod | Description |
| :--- | :---: | :--- |
| `SUPABASE_URL` | Yes | Your Supabase project URL (`https://<project>.supabase.co`). |
| `SUPABASE_SERVICE_ROLE_KEY` | Yes | Supabase `service_role` key used server-side for DB inserts & `sos-audio` bucket uploads. Never ship this in the Android app. |
| `JWT_SECRET` | Yes | HS256 JWT signing key (**at least 32 characters**). App refuses to start without it outside mock test mode. |
| `SEED_CAMPUS_ID` | Seeding only | Target `campus_id` assigned to seeded guards and students by `python -m backend.scripts.seed_users`. |
| `ALLOWED_ORIGINS` | Optional | Comma-separated CORS allowlist (defaults to same-origin only when unset). |
| `MAP_TILE_URL` | Recommended (Console) | Leaflet tile URL template for `/dashboard` (optional `{key}` placeholder filled from `MAP_TILE_KEY`). Console never falls back to `tile.openstreetmap.org`. |
| `MAP_TILE_KEY` | If `{key}` used | Secret API key substituted into `MAP_TILE_URL` (restricted by allowed origin at provider). |
| `MAP_TILE_ATTRIBUTION` | Recommended (Console) | Required tile provider attribution string rendered on `/dashboard`. |
| `MAP_TILE_MAX_ZOOM` | Optional | Integer max zoom for Leaflet tile layer (`1`–`22`, defaults to `19`). |
| `SENTRY_DSN` | Recommended | Sentry DSN for backend error tracking (disabled when blank). Strict `before_send` scrubbing removes auth headers, bodies, tokens, PINs, audio links/paths, and precise coordinates. |
| `SENTRY_ENVIRONMENT` | Optional | Sentry environment tag (defaults to `production` on Render, `development` locally). |
| `SENTRY_TRACES_SAMPLE_RATE` | Optional | Defaults to `0.0` (errors only, no performance tracing overhead). |
| `UPSTASH_REDIS_URL` | Recommended | `rediss://default:<password>@<endpoint>.upstash.io:6379`. Falls back to pure-Python Haversine if unset. |
| `FIREBASE_CREDENTIALS_JSON` | Recommended (Cloud) | Full Firebase Service Account JSON string **or base64-encoded JSON string** (ideal for Render/cloud env vars). |
| `FIREBASE_CREDENTIALS_PATH` | Optional (Local) | Local path to `firebase-service-account.json` (git-ignored) if not using `FIREBASE_CREDENTIALS_JSON`. |
| `ASAP_USE_LOCAL_MOCK` | Tests only | Set to `1` in automated tests to guarantee zero external network calls (`Test Campus (mock)` fixture). |

> **Firebase Android Note:** `apps/student/android/app/google-services.json` and `apps/guard/android/app/google-services.json` are intentionally git-ignored. Place your Firebase Android configs there before building the Android APKs locally (see [`CONTRIBUTING.md`](CONTRIBUTING.md)).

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

### Local development (console without Supabase)

To test `/dashboard` locally without connecting Supabase, run with both mock flags enabled:

```bash
ASAP_USE_LOCAL_MOCK=1 ASAP_MOCK_SEED_USERS=1 uvicorn backend.main:app --reload --host 0.0.0.0 --port 8000
```

This loads the synthetic `"Test Campus (mock)"` fixture and creates temporary in-memory `ADM_01`, `GRD_01`, and `STU_101` accounts at startup, printing their randomly generated one-time passwords and PINs to stdout once. The server refuses to start if `ASAP_MOCK_SEED_USERS=1` is set without `ASAP_USE_LOCAL_MOCK=1`.

### 2. Run / Build the Dart Package & Android Apps

```bash
# Shared core package
cd packages/asap_core && dart pub get && dart analyze && dart test

# Student app (apps/student)
cd apps/student
flutter pub get && flutter analyze && flutter test
flutter run --dart-define=ASAP_API_BASE_URL=http://10.0.2.2:8000
flutter build apk --debug
# Output: apps/student/build/app/outputs/flutter-apk/app-debug.apk

# Guard app (apps/guard)
cd apps/guard
flutter pub get && flutter analyze && flutter test
flutter run --dart-define=ASAP_API_BASE_URL=http://10.0.2.2:8000
flutter build apk --debug
# Output: apps/guard/build/app/outputs/flutter-apk/app-debug.apk
```

* **Local Emulator Backend URL:** pass `--dart-define=ASAP_API_BASE_URL=http://10.0.2.2:8000` (or enter `http://10.0.2.2:8000` in the server URL field on the login screen)
* **Cloud Render URL:** `https://<your-service>.onrender.com` (default when `ASAP_API_BASE_URL` is omitted)

---

## Cloud Deploy on Render.com (Singapore)

1. Push this repository to GitHub (confirm `backend/.env`, `backend/data/campuses/pw_lko_demo.json`, `backend/firebase-service-account.json`, `apps/student/android/app/google-services.json`, and `apps/guard/android/app/google-services.json` do **not** appear in `git status`).
2. In the [Render Dashboard](https://dashboard.render.com), click **New + -> Blueprint** and select your repo. `render.yaml` configures:
   - `region: singapore` (closest Render region to India)
   - `plan: free` by default (switch to `starter`, ~\$7/month always-on, for a real campus pilot to eliminate the Free tier's 15-minute idle spin-down and 30–60s cold starts)
   - `--workers 1 --proxy-headers` (single worker **required** so the in-memory login rate limiter stays consistent across requests)
   - `healthCheckPath: /health` (zero-dependency liveness probe)
3. Populate `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY`, `JWT_SECRET` (>= 32 chars), `UPSTASH_REDIS_URL`, `FIREBASE_CREDENTIALS_JSON`, and `SENTRY_DSN`.
4. Open `https://<your-app>.onrender.com/health`, `https://<your-app>.onrender.com/health/ready`, and `https://<your-app>.onrender.com/dashboard`.
5. **Test Sentry Scrubbing:** Run `python -m backend.scripts.sentry_check` when `SENTRY_DSN` is set to confirm the single verification event arrives in Sentry with fake tokens, passwords, PINs, signed URLs, and coordinates replaced by `[Filtered]` (does nothing if `SENTRY_DSN` is empty).

> **Important on Switching Regions in Render:** Render does **not** move an existing web service between regions. If you currently run a service in Oregon/US or EU and move to Singapore, you must create a **new Render service** in Singapore, which gives you a **new `https://<service>.onrender.com` URL**. Whenever that URL changes, update:
> 1. The backend URL setting in **`apps/student`** and **`apps/guard`** (rebuilding any hardcoded/default URL in the apps and updating the URL field during testing).
> 2. `ALLOWED_ORIGINS` (if serving an external frontend) and any external keep-warm pinger / uptime monitor pointing to `/health`.

### Choosing a Map Tile Provider

Public `tile.openstreetmap.org` servers are not meant for production apps and block traffic that violates their tile usage policy. The console loads its tile URL, attribution, and zoom limit from `/api/v1/campus/config` and shows a non-blocking `"Map tiles not configured"` notice (with markers still active) when `MAP_TILE_URL` is unset:

- **Demo:** Use a hosted map tile provider's free tier (for example MapTiler, Stadia Maps, Thunderforest, or Geoapify) and copy its XYZ/raster Leaflet template into `MAP_TILE_URL`, its API key into `MAP_TILE_KEY`, and its required credit line into `MAP_TILE_ATTRIBUTION`.
- **Pilot:** Use a paid hosted plan with an explicit SLA or self-host static/PMTiles tiles for your campus bounds so external rate limits cannot blank out the guard map during an incident.
- **Key restriction (important):** Because Leaflet fetches map tiles directly from the guard's browser, the resolved tile URL (including `MAP_TILE_KEY` when `{key}` is used) is visible in browser network requests after sign-in. Always lock your tile provider API key in the provider dashboard to your exact console origin(s) (e.g. `https://<your-app>.onrender.com/*` and `http://localhost:8000/*` during local testing).

---

## Provisioning Campuses, Users & Live Demo Flow

Run all database migrations (`backend/migrations/001_auth.sql` through `005_lifecycle.sql`, or `backend/schema.sql` + `service_role` grants on a fresh database) in Supabase first, then seed campuses and users from the repository root using module syntax:

```bash
# 1. Fill real coordinates & phone numbers in backend/data/campuses/<campus>.json, then seed:
python -m backend.scripts.seed_campus --file backend/data/campuses/lpu.json

# 2. Provision 1 cross-campus admin (ADM_01), 3 guards (GRD_01..GRD_03), and 2 students (STU_101, STU_102):
SEED_CAMPUS_ID=lpu python -m backend.scripts.seed_users
```

*(Both scripts refuse campuses that still contain `0.0` coordinates or `TODO` placeholders unless `--allow-placeholders` is passed explicitly.)*

1. **Setup (10s):** Open `https://<your-app>.onrender.com/dashboard` (or `http://localhost:8000/dashboard`) and sign in with a provisioned guard or admin account (console session token stays in memory only; map centers automatically via `/api/v1/campus/config`).
2. **Trigger & Asymmetric Routing (20s):** Trigger SOS, show the 5-second haptic countdown + **Slide to Cancel**, let it reach `0`, and point out the matched Safe Haven route and **Full-Screen Visual OTP** (e.g., `AMBER FALCON`).
3. **Visual OTP & Guard Dashboard Live Sync (20s):** Expand the Visual OTP card full-screen for guard verification at 10 meters; match with the pulsing red pin and badge on the Guard Dashboard.
4. **Silent Duress PIN + Private Audio Forensics (30s):** Enter the student's provisioned **Duress PIN** on Deactivate / PIN. Show the phone faking *"Alert Cancelled — System Normal"* while the Guard Dashboard flashes **`CODE RED — DURESS`** and rolling 30s `.m4a` clips continue uploading with `SHA-256 Verified ✓` played via short-lived 10-minute signed URLs. Enter the student's **Real PIN** on a normal SOS to resolve it cleanly.
5. **Offline Dead-Zone Resilience (30s):** Enable **Airplane Mode**, trigger SOS, let audio clips queue in SQLite, point out local Haversine Safe Haven routing + amber **`Offline Queue`** banner + **Send Offline SOS via SMS**, then turn Airplane Mode **OFF** and let queued items flush.
