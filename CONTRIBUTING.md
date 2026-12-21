# Contributing to Project ASAP

Thanks for contributing to **Project ASAP**! Please read this guide before setting up your local environment or opening a pull request.

---

## Repository Layout

| Path | Role |
| :--- | :--- |
| `backend/` | FastAPI API (`main.py`), Argon2id + HS256 JWT auth (`auth.py`), Supabase Postgres & signed-URL `sos-audio` storage (`db.py`), Upstash Redis GEO + Haversine fallback (`redis_geo.py`, `geo_math.py`), Firebase Admin FCM push dispatch (`fcm_service.py`), Sentry PII scrubbing (`observability.py`), SQL schema/migrations (`schema.sql`, `migrations/`), seeding modules (`scripts/`), and `pytest` suite (`tests/`). |
| `apps/student/` | Student SOS Flutter + Kotlin Android app (`com.asap.mobile_app`): student login, 5s countdown, PIN-protected cancel & silent duress stealth mode, honest GPS capture, rolling 30s `.m4a` SHA-256 recording, SQLite offline store-and-forward + SMS fallback, and foreground wake service. |
| `apps/guard/` | ASAP Guard Flutter + Kotlin Android responder app (`com.asap.guard`): guard/admin login, data-only FCM + locked-screen `STREAM_ALARM` alert (`GuardAlarmForegroundService.kt`), Android setup/permission checks, live incident list & map, signed-URL audio playback, and acknowledge/en-route/request-resolve lifecycle controls. |
| `packages/asap_core/` | Shared Dart package used by both Flutter apps: REST client (`ApiService`), shared data models, and offline Haversine + `sms:` URI builder (`LocalGeoMath`). |
| `web/console/` | Single-file dark-mode Leaflet.js Guard Web Console (`index.html`), served at `/dashboard` by the FastAPI backend. |

---

## Prerequisites

- **Flutter:** `3.50.1` (`stable` channel)
- **Dart SDK:** `^3.14.0` (bundled with Flutter `3.50.1`)
- **Python:** `3.12.8` (matches `render.yaml`; Python 3.12+ works locally)
- **Android Studio & Android SDK:** JDK 17, Android Gradle Plugin `9.3.1`, Gradle `9.5.0`, `minSdk` 24+ (`apps/guard` requires `compileSdk` 37+ for `flutter_local_notifications`)

---

## Backend Setup (Use Your Own Dev Infrastructure)

> **Important:** Always create your **own** development Supabase project and Upstash Redis database. Never point local development or test scripts at shared live databases.

1. **Create a virtual environment and install dependencies** (from repo root):

   ```bash
   python3 -m venv backend/venv
   source backend/venv/bin/activate
   pip install -r backend/requirements.txt
   ```

2. **Create `backend/.env` from the template** (never commit `backend/.env`):

   ```bash
   cp backend/.env.example backend/.env
   ```

   Fill the core variables in `backend/.env`:

   - `SUPABASE_URL` & `SUPABASE_SERVICE_ROLE_KEY`: From your own dev Supabase project (**Project Settings -> API**). Use the `service_role` key server-side only; never put it in mobile apps.
   - `JWT_SECRET`: Generate your own random secret of at least 32 characters (e.g. `python3 -c "import secrets; print(secrets.token_urlsafe(32))"`).
   - `UPSTASH_REDIS_URL`: From your own dev Upstash Redis database (**Details -> Connect**, `rediss://default:<password>@<endpoint>.upstash.io:6379`). Optional — backend falls back to Python Haversine if unset.
   - `FIREBASE_CREDENTIALS_JSON` or `FIREBASE_CREDENTIALS_PATH`: Service-account JSON string (or base64) or path to a local git-ignored file (e.g. `backend/firebase-service-account.json`) from your Firebase project (**Project Settings -> Service accounts -> Generate new private key**). Leave blank if running without FCM pushes.
   - Optional: `MAP_TILE_URL`, `MAP_TILE_KEY`, `MAP_TILE_ATTRIBUTION` (from your own map tile provider, origin-restricted to `http://localhost:8000/*`), `SENTRY_DSN` (leave blank locally), `SEED_CAMPUS_ID`, `SEED_*` overrides (leave `SEED_*` secrets blank to auto-generate random one-time dev credentials), and `SOS_ACK_TIMEOUT_SECONDS` (default `120`, range `1–3600` seconds before an unacknowledged SOS escalates to admin review).

3. **Initialize or migrate your dev Supabase database and private storage bucket**:
   - **Fresh database:** In Supabase **SQL Editor**, run [`backend/schema.sql`](backend/schema.sql) to create all tables (`campuses`, `users`, `sanctuaries`, `incidents`, `cancelled_client_sos`, `incident_events`, `audio_evidence`), immutability triggers (`prevent_evidence_mutation`), and indexes.
   - **Existing database upgrades:** Apply pending SQL migrations under `backend/migrations/` in numeric order (`001_auth.sql` through `008_batch_b_status_escalation.sql`), including:
     - [`backend/migrations/006_client_sos_id.sql`](backend/migrations/006_client_sos_id.sql): adds `incidents.client_sos_id` unique per-student index, `users.offline_pin_bundle`, and `cancelled_client_sos` tombstones for idempotent SOS retries and offline cancel sync.
     - [`backend/migrations/007_guarded_resolve.sql`](backend/migrations/007_guarded_resolve.sql): adds guarded resolve-request / needs-admin-review / admin-close / requester-duress-mask columns and constraints, `'system'` actor role for timeout audit logs, and append-only/immutability triggers on `incident_events` and `audio_evidence` (cascade `DELETE FROM incidents ...`, `TRUNCATE ... CASCADE`, and `SET LOCAL asap.allow_cleanup = 'on'` cleanup remain supported).
     - [`backend/migrations/008_batch_b_status_escalation.sql`](backend/migrations/008_batch_b_status_escalation.sql): adds `incidents.ack_deadline_at`, `incidents.unacked_escalated_at`, `incidents.duress_masked_guard_ids`, and `incidents.late_duress_reopened_at`, partial index `idx_incidents_unacked_ack_deadline`, `'unacknowledged_timeout'` / `'late_offline_duress'` review reasons, and `'ack_timeout_escalated'` lifecycle event constraint values so unacknowledged auto-escalation and late offline duress reopen survive restarts and stay hidden from prior responders.
   - Ensure `service_role` grants and PostgREST schema reload are applied (included in `005`–`008`):

     ```sql
     GRANT USAGE ON SCHEMA public TO service_role;
     GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
     GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO service_role;
     ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO service_role;
     ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;
     NOTIFY pgrst, 'reload schema';
     ```

   - In Supabase **Storage**, create a **private** bucket named `sos-audio` (`public = false`). Audio clips are accessed exclusively through short-lived signed URLs.

4. **Seed a campus and dev users as Python modules** (from repo root):

   ```bash
   # Dev/placeholder campus (pass --allow-placeholders only for local dev)
   python -m backend.scripts.seed_campus --file backend/data/campuses/demo.json --allow-placeholders

   # Provision ADM_01, GRD_01..GRD_03, and STU_101..STU_102 for that campus
   SEED_CAMPUS_ID=demo python -m backend.scripts.seed_users --allow-placeholders
   ```

   *(To seed real campus coordinates/phones locally without committing them, copy `backend/data/campuses/pw_lko_demo.example.json` to an ignored path or local scratch file and pass `--file ...` without `--allow-placeholders`.)*

5. **Start Uvicorn** (from repo root; `--host 0.0.0.0` allows phones on your LAN to connect):

   ```bash
   uvicorn backend.main:app --reload --host 0.0.0.0 --port 8000
   ```

   For offline/mock-only console testing without Supabase:

   ```bash
   ASAP_USE_LOCAL_MOCK=1 ASAP_MOCK_SEED_USERS=1 uvicorn backend.main:app --reload --host 0.0.0.0 --port 8000
   ```

---

## Running Tests

Run all four test suites before opening a PR:

- **Backend** (uses `ASAP_USE_LOCAL_MOCK=1` so no external network calls occur):

  ```bash
  ASAP_USE_LOCAL_MOCK=1 pytest backend/tests -v
  ```

- **Shared Dart package (`packages/asap_core`)**:

  ```bash
  cd packages/asap_core && dart pub get && dart analyze && dart test
  ```

- **Student app (`apps/student`)**:

  ```bash
  cd apps/student && flutter pub get && flutter analyze && flutter test
  ```

- **Guard app (`apps/guard`)**:

  ```bash
  cd apps/guard && flutter pub get && flutter analyze && flutter test
  ```

---

## Firebase Setup (Android)

- Each developer needs **their own Firebase project** (registering Android apps `com.asap.mobile_app` and `com.asap.guard`) **or an explicit invite** to the team's dev Firebase project.
- Place downloaded configs at:
  - `apps/student/android/app/google-services.json`
  - `apps/guard/android/app/google-services.json`
- **`google-services.json` is NEVER committed** (`**/google-services.json` is git-ignored) and is shared privately out-of-band.

---

## Running on an Android Emulator or Physical Phone

By default `ApiService.defaultBaseUrl` targets the hosted Render URL unless overridden with `--dart-define=ASAP_API_BASE_URL=...`. No default fallback phone number exists anywhere in the code (`kFallbackSmsGatewayNumber` defaults to empty `''`); for offline SMS fallback testing, pass `--dart-define=ASAP_FALLBACK_SMS_NUMBER=+91XXXXXXXXXX` (using a test number you control, never commit real numbers).

- **Android Emulator** (`10.0.2.2` maps to your host machine's `localhost`):

  ```bash
  # Student app
  cd apps/student && flutter run \
    --dart-define=ASAP_API_BASE_URL=http://10.0.2.2:8000 \
    --dart-define=ASAP_FALLBACK_SMS_NUMBER=+91XXXXXXXXXX

  # Guard app
  cd apps/guard && flutter run \
    --dart-define=ASAP_API_BASE_URL=http://10.0.2.2:8000
  ```

- **Physical Phone on the same Wi-Fi / LAN** (replace `<LAN_IP>` with your computer's local IP, e.g. `192.168.1.50`):

  ```bash
  # Student app
  cd apps/student && flutter run \
    --dart-define=ASAP_API_BASE_URL=http://<LAN_IP>:8000 \
    --dart-define=ASAP_FALLBACK_SMS_NUMBER=+91XXXXXXXXXX

  # Guard app
  cd apps/guard && flutter run \
    --dart-define=ASAP_API_BASE_URL=http://<LAN_IP>:8000
  ```

### Gradle Wrapper Local-Path Note

If you temporarily edit `apps/student/android/gradle/wrapper/gradle-wrapper.properties` (or `apps/guard/...`) to set `distributionUrl` to a local `file:///...` Gradle archive for offline builds, **do not commit that change**. Keep `https\://services.gradle.org/distributions/gradle-9.5.0-all.zip` in Git.

---

## Branching, Secrets & Hygiene Rules

- Work on a dedicated feature branch and open a Pull Request.
- **Never push directly to `main`** and never force-push shared branches.
- **Never commit secrets, passwords, or phone numbers**: keep `backend/.env`, `backend/firebase-service-account.json`, `backend/data/campuses/pw_lko_demo.json`, `**/google-services.json`, `**/local.properties`, `*.jks`, `*.keystore`, and `key.properties` out of Git.
- **Never paste tokens, credentials, PINs, or Supabase signed audio URLs** into logs, terminal dumps, PR comments, or GitHub issues.

---

## Security-Sensitive Areas (Extra Review Required Before Merging)

Changes touching any of the following areas require careful security review before merge:

1. **Auth:** `backend/auth.py`, `backend/main.py` (login, RBAC, single-owner FCM registration), `packages/asap_core/lib/api_service.dart`, `apps/student/lib/services/auth_session_service.dart`, `apps/student/lib/screens/login_screen.dart`, `apps/guard/lib/services/guard_session_service.dart`, `apps/guard/lib/screens/guard_login_screen.dart`.
2. **PIN handling:** `backend/auth.py` (Argon2id PIN hashing/verification and shared PIN attempt rate limiter), `backend/main.py` (`/api/v1/auth/verify-pin`), `backend/scripts/seed_users.py`.
3. **Cancel, resolve-request, and duress logic:** `backend/main.py` (`/api/v1/sos/{incident_id}/cancel`, `/cancel-by-client`, `/resolve-request`, `/resolve-request/respond`, `/admin-close`, `/my-active`, `incident_events`), `backend/db.py`, `apps/student/lib/main.dart` (hidden cancel, confirm prompt, fake-idle stealth mode, no PIN-free exits), `apps/student/lib/services/offline_queue_service.dart` (atomic offline-cancel and offline duress confirm sync), `web/console/index.html` (`CODE RED — DURESS`, `NEEDS ADMIN REVIEW` banner/sound, and admin-only close).
4. **Location handling:** `backend/main.py`, `backend/db.py`, `backend/redis_geo.py`, `backend/geo_math.py`, `backend/migrations/004_location_meta.sql`, `backend/observability.py` (PII coordinate scrubbing), `apps/student/lib/services/location_service.dart`, `packages/asap_core/lib/local_geo_math.dart` (never invent `(0, 0)` or fake coordinates; preserve `live` / `stale` / `unavailable` status).
5. **Alarm service:** `apps/guard/android/app/src/main/kotlin/com/asap/guard/GuardAlarmForegroundService.kt`, `AsapGuardMessagingService.kt`, `MainActivity.kt`, `apps/guard/android/app/src/main/AndroidManifest.xml`, `apps/guard/lib/services/guard_alarm_platform.dart`, `apps/guard/lib/screens/guard_alarm_screen.dart`, `apps/guard/lib/screens/guard_setup_check_screen.dart`, `apps/student/android/app/src/main/kotlin/com/asap/mobile_app/AsapForegroundService.kt`, and `backend/fcm_service.py`.
