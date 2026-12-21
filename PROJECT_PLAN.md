# SAFE: High-Reliability Emergency Response System
## Master Specification & Project Plan

---

## 1. Executive Summary & Project Charter

### 1.1 Objective
Design and implement a high-reliability, latency-minimized emergency response system tailored for personal safety—specifically women's safety in urban, campus, and industrial micro-territories. The platform is engineered to bridge the critical **10–15 minute arrival latency gap** of municipal emergency services (e.g., Police / ERSS 112).

### 1.2 Core Philosophy: The Verified Safety Mesh
Traditional crowdsourced SOS apps fail in critical moments due to two fundamental flaws:
1. **Bystander Apathy & Unvetted Bystanders:** Broadcasting alerts to unverified public crowds creates safety liabilities, variable response quality, and potential ambush risks.
2. **Cold-Start Density Deficit:** City-wide deployment spreads responder density too thin to guarantee rapid physical response.

**The Solution:** Transition from open public broadcasts to a **Verified Safety Mesh**:
- **Designated Sanctuaries:** Vetted, 24/7 commercial & institutional locations (pharmacies, fuel stations, campus gates, convenience stores, security kiosks) with fixed physical presence and CCTV coverage.
- **Dedicated Security Wardens:** Campus security officers, institutional quick-response teams (QRT), and beat marshals.
- **Vetted Community Responders:** Accredited volunteers trained and bound by verification protocols.

### 1.3 Scope Boundaries (Phase 1)
- **Bounded Micro-Territories:** Deployment is strictly limited to bounded operational zones (e.g., University Campus, Tech Park, or Gated Residential Township) to guarantee responder density.
- **No Unauthenticated Broadcasting:** All incident dispatches are directed exclusively to verified nodes, institutional control rooms, and designated emergency contacts.
- **Zero-Latency Ingestion:** Architectural focus remains on sub-second alert dispatch, deterministic background device wake-ups, and survivability under network degradation.

---

## 2. System Architecture Blueprint

```
+-----------------------------------------------------------------------------------+
|                            CLIENT-SIDE SUBSYSTEM                                  |
|                                                                                   |
|  [Hardware Key Sequence]     [BLE Fob (nRF52/ESP32)]     [On-Screen SOS Slider]   |
|            \                            |                           /             |
|             +-------------------> [Trigger Handler] <--------------+              |
|                                         |                                         |
|                           [5s Haptic Abort Window]                                |
|                           (Duress PIN Intercept)                                  |
|                                         |                                         |
|                  +----------------------+----------------------+                  |
|                  |                                             |                  |
|                  v                                             v                  |
|     [High-Accuracy GPS Engine]                    [Encrypted Evidence Buffer]     |
|   (PRIORITY_HIGH_ACCURACY, 1Hz)                  (AES-256 Circular Audio/Video)  |
|                  |                                             |                  |
|                  v                                             v                  |
|      [Network Dispatch Queue]                     [WorkManager Flush Daemon]     |
|    (Failover to Encrypted SMS)                    (Push to Cloudflare R2 / S3)    |
+-----------------------------------------------------------------------------------+
                                         |
                                         | HTTPS / WSS / GSM SMS
                                         v
+-----------------------------------------------------------------------------------+
|                        BACKEND & SPATIAL INGESTION SUBSYSTEM                      |
|                                                                                   |
|       [API Gateway / Load Balancer] <--------> [SMS Inbound Webhook (Twilio)]    |
|                     |                                                             |
|                     v                                                             |
|           [FastAPI / Go Ingest Service]                                           |
|            - POST /api/v1/sos/trigger                                             |
|            - WS /ws/v1/telemetry/{session_id}                                     |
|                     |                                                             |
|        +------------+------------+                                                |
|        |                         |                                                |
|        v                         v                                                |
|   [Redis Cluster]          [PostgreSQL + PostGIS]                                 |
|   - Spatial Index (GEO)    - Incident Audit Logs                                  |
|   - Active Sessions        - Verified Sanctuaries Registry                        |
|   - Dynamic Mesh Tracking  - Responder Credentials                                |
|        |                                                                          |
|        v                                                                          |
|   [Dispatch & Matchmaking Engine]                                                 |
|   - GEORADIUS (200m - 500m lookup)                                                |
|   - Multi-Tier Fanout Pipeline                                                    |
+-----------------------------------------------------------------------------------+
             |                                              |
             v                                              v
+-----------------------------+               +-------------------------------------+
|      TIER 1 DISPATCH        |               |          TIER 2 DISPATCH            |
| - Campus Control Room WebUI |               | - Push (FCM High-Priority Data)     |
| - Police / ERSS 112 Webhook |               | - Nearest Verified Responders       |
| - SMS/Voice Call to Family  |               | - Commercial Sanctuaries (Kiosks)   |
+-----------------------------+               +-------------------------------------+
```

### 2.1 Client-Side Subsystem (Android & Peripherals)

#### Trigger Layer
- **Primary (Hardware Sequence):** Intercepted via an Android Accessibility Service / `KeyEvent` listener detecting multi-press power/volume button patterns (e.g., 4 consecutive power button clicks within 2.5s).
- **Secondary (Discrete BLE Fob):** Ultra-low-power peripheral (nRF52840 or ESP32-C3) running a custom GATT profile. Broadcasts an encrypted alert beacon upon physical button depression, waking the Android companion app from deep sleep via `ScanFilter` and `PendingIntent`.
- **Tertiary (Interactive Slider):** In-app SOS slider with a mandatory 5-second countdown accompanied by distinct non-audible haptic pulse feedback, allowing immediate accidental cancellation.

#### Telemetry & Sensor Management
- **Standby Mode (Zero Drain):** Geofencing via Google Play Services `GeofencingClient` registered on micro-territory bounds and cellular cell towers / BSSID transitions. Zero active GNSS polling while idle.
- **Active SOS Mode (Immediate Escalation):**
  - Spin up an Android `ForegroundService` with `FOREGROUND_SERVICE_TYPE_LOCATION | FOREGROUND_SERVICE_TYPE_MICROPHONE`.
  - Attach an ongoing, non-dismissible notification with priority `IMPORTANCE_HIGH`.
  - Acquire `PARTIAL_WAKE_LOCK` and register `LocationRequest.Builder(Priority.PRIORITY_HIGH_ACCURACY, 1000)`.

#### Resilient Evidence Buffering
- **Circular Buffer:** Continuous rolling 30-second audio buffer captured in memory via AudioRecord (16kHz mono, OPUS-encoded).
- **Local Storage Encryption:** AES-256-GCM encrypted chunks staged to the application sandbox using Android Keystore-backed Master Key.
- **Offline-First Flushing:** Android `WorkManager` with `Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED)` to sync evidence to object storage (Cloudflare R2 / AWS S3) once connectivity restores.

### 2.2 Backend & Spatial Ingestion Subsystem

#### API & Event Ingestion
- **Framework:** Go or Python (FastAPI with `uvloop`) optimized for P99 ingestion latency under 20ms.
- **Bidirectional Telemetry:** Dedicated WebSocket endpoint `/ws/v1/telemetry/{incident_id}` multiplexing dynamic GPS breadcrumbs, battery level, bearing, and device status to connected dispatchers.

#### Spatial Indexing & Matchmaking
- **In-Memory Cache (Redis GEO):**
  - Live positions of mobile responders indexed with `GEOADD responders:active <lon> <lat> <responder_id>`.
  - Static sanctuaries indexed under `GEOADD sanctuaries:fixed <lon> <lat> <sanctuary_id>`.
  - Sub-10ms lookup using `GEOSEARCH responders:active FROMLONLAT <lon> <lat> BYRADIUS 500 m WITHDIST WITHCOORD`.
- **Relational Persistence (PostgreSQL + PostGIS):**
  - Spatial columns (`GEOMETRY(Point, 4326)`) storing authoritative incident histories, spatial coverage polygons of micro-territories, responder audit trails, and evidence logs.

#### Multi-Tier Dispatch Pipeline
- **Tier 1 (Institutional & Family):**
  - Instant WebSocket push to Campus Control Room console.
  - Cellular SMS / automated Voice IVR triggers to designated primary emergency contacts.
- **Tier 2 (Mesh Nodes):**
  - Firebase Cloud Messaging (FCM) `high_priority` data-only messages (bypassing Android Doze mode) dispatched to the closest $N$ verified sanctuaries and active marshals within 200m–500m radius.

---

## 3. Data Flow & State Machine

### 3.1 Logical Flow Diagram

```
[Trigger Initiated: BLE Fob / 4x Power Key / UI Slider]
                         │
                         ▼
             [5s Silent Cancel Window]
                         │
        ┌────────────────┴────────────────┐
   [Cancelled?]                      [No Cancel]
        │                                 │
     (Abort)          ┌───────────────────┴───────────────────┐
                      ▼                                       ▼
         [High-Precision GPS Acquired]           [Begin Encrypted Audio Capture]
                      │                                       │
                      ▼                                       ▼
         [POST /api/v1/sos/trigger]              [Staging AES-256 Chunks to Buffer]
                      │                                       │
                      │ (If Network Fails)                    ▼
                      ├─► [Fallback: Encrypted SMS]     [WorkManager Upload to S3/R2]
                      ▼
            [Backend API Router]
                      │
         ┌────────────┴────────────┐
         ▼                         ▼
   [PostGIS Save]          [Redis GEO Lookup]
  (Incident Stored)       (500m Target Search)
                                   │
                 ┌─────────────────┴─────────────────┐
                 ▼                                   ▼
          [Tier 1 Dispatch]                   [Tier 2 Dispatch]
         - Control Room Dashboard             - FCM High-Priority Data Push
         - Primary Contacts (SMS)             - Sanctuary Kiosks & Wardens
```

### 3.2 Mobile State Engine Machine

```
      +-------------------------------------------------------+
      |                       STANDBY                         |
      |   (Passive Geofence Listener, BLE Background Scan)    |
      +-------------------------------------------------------+
                                  |
                    Trigger Detected (Key/BLE/UI)
                                  v
      +-------------------------------------------------------+
      |                 COUNTDOWN (5 Seconds)                 |
      |         - Distinct Haptic Vibration Pattern           |
      |         - Full Screen Abort Target Available          |
      +-------------------------------------------------------+
            /                                   \
   Abort Swiped                              Timer Expired / Instant Force
          /                                       \
         v                                         v
+------------------+                   +----------------------------------+
| STANDBY RESTORED |                   |            ACTIVE_SOS            |
+------------------+                   | - Foreground Service Activated   |
                                       | - High Accuracy GNSS Engaged     |
                                       | - Audio Evidence Stream Started  |
                                       | - Network Dispatch Initiated     |
                                       +----------------------------------+
                                                       |
                                        +--------------+--------------+
                                        |                             |
                                 Duress PIN Input             Regular PIN Input
                                        |                             |
                                        v                             v
                        +----------------------------+      +-------------------+
                        |       SILENT_DURESS        |      |     RESOLVED      |
                        | - UI mimics "SOS Cancelled"|      | - Service Stop    |
                        | - Telemetry & mic continue |      | - Incident Closed |
                        | - Flagged to Control Room  |      +-------------------+
                        +----------------------------+
```

---

## 4. Hardware Interface & BLE Peripheral Specification

### 4.1 Hardware Parameters
- **SoC:** Nordic nRF52840 or Espressif ESP32-C3.
- **Form Factor:** Discreet keychain fob or wearable jewelry button.
- **Battery:** CR2032 coin cell (target lifespan: > 12 months in deep sleep).
- **Trigger:** Recessed tactile button requiring deliberate double-click or long-press (1.5s) to eliminate physical false triggers.

### 4.2 GATT Profile & Advertising Spec
- **Standby:** Ultra-low advertising rate (1 Hz, advertising non-connectable beacon with rolling HMAC token).
- **Activated:** Immediate switch to connectable high-frequency advertising (20 ms interval, TX Power +4 dBm) with emergency service UUID.
- **Handshake Latency:** Target wake-to-app-acknowledgment $\le 500\text{ ms}$.

---

## 5. Database Schema & Data Models

### 5.1 Relational Architecture (PostgreSQL + PostGIS)

```sql
-- Extensions
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- Enumerations
CREATE TYPE user_role AS ENUM ('CITIZEN', 'RESPONDER', 'SANCTUARY_OPERATOR', 'ADMIN');
CREATE TYPE incident_status AS ENUM ('TRIGGERED', 'DISPATCHED', 'ACKNOWLEDGED', 'RESOLVED', 'FALSE_ALARM', 'DURESS');
CREATE TYPE responder_type AS ENUM ('CAMPUS_WARDEN', 'SECURITY_GUARD', 'COMMERCIAL_SANCTUARY', 'CERTIFIED_VOLUNTEER');

-- Users & Identities
CREATE TABLE users (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    phone_number VARCHAR(20) UNIQUE NOT NULL,
    full_name VARCHAR(100) NOT NULL,
    role user_role DEFAULT 'CITIZEN',
    duress_pin_hash VARCHAR(255) NOT NULL,
    primary_contacts JSONB DEFAULT '[]'::jsonb, -- Array of [{name, phone, relation}]
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW()
);

-- Sanctuaries & Fixed Safe Nodes
CREATE TABLE sanctuaries (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    name VARCHAR(150) NOT NULL,
    type responder_type NOT NULL,
    operating_hours JSONB NOT NULL, -- e.g., {"is_24_7": true}
    phone_number VARCHAR(20) NOT NULL,
    location GEOMETRY(Point, 4326) NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    verification_token VARCHAR(100),
    created_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE INDEX idx_sanctuaries_location ON sanctuaries USING GIST(location);

-- Incidents
CREATE TABLE incidents (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    user_id UUID REFERENCES users(id) ON DELETE CASCADE,
    status incident_status DEFAULT 'TRIGGERED',
    initial_location GEOMETRY(Point, 4326) NOT NULL,
    current_location GEOMETRY(Point, 4326) NOT NULL,
    is_duress BOOLEAN DEFAULT FALSE,
    trigger_method VARCHAR(30) NOT NULL, -- 'BLE_FOB', 'POWER_KEY', 'UI_SLIDER', 'SMS_FALLBACK'
    dispatched_nodes JSONB DEFAULT '[]'::jsonb,
    acknowledged_by UUID REFERENCES users(id),
    resolved_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE INDEX idx_incidents_location ON incidents USING GIST(current_location);
CREATE INDEX idx_incidents_status ON incidents(status);

-- Evidence Assets
CREATE TABLE incident_evidence (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    incident_id UUID REFERENCES incidents(id) ON DELETE CASCADE,
    storage_url TEXT NOT NULL,
    encryption_fingerprint VARCHAR(128) NOT NULL,
    media_type VARCHAR(50) NOT NULL, -- 'audio/ogg;codecs=opus'
    chunk_index INT NOT NULL,
    created_at TIMESTAMPTZ DEFAULT NOW()
);
```

### 5.2 Redis In-Memory Geospatial Schema
- `sanctuaries:fixed`: Geo set containing all verified static locations.
- `responders:active`: Geo set containing real-time coordinates of on-duty patrol personnel.
- `incident:telemetry:<incident_id>`: Time-series stream of live GNSS points with 24-hour TTL.

---

## 6. API Specifications (REST, WebSocket, FCM)

*Note (Step 6): The student app should call `GET /health` on launch to warm the server before any SOS trigger.*

### 6.1 Core Endpoints
1. `POST /api/v1/sos/trigger`
   - **Payload:**
     ```json
     {
       "timestamp": 1728123456789,
       "latitude": 12.971598,
       "longitude": 77.594566,
       "accuracy_meters": 4.5,
       "trigger_source": "BLE_FOB",
       "battery_pct": 82
     }
     ```
   - **Response:**
     ```json
     {
       "incident_id": "8e3c1b6d-74d2-49cf-939e-2f5a8cb51f11",
       "status": "DISPATCHED",
       "ws_stream_url": "wss://api.safe.internal/ws/v1/telemetry/8e3c1b6d-74d2-49cf-939e-2f5a8cb51f11",
       "mesh_nodes_notified": 4
     }
     ```

2. `POST /api/v1/sos/cancel`
   - **Payload:**
     ```json
     {
       "incident_id": "8e3c1b6d-74d2-49cf-939e-2f5a8cb51f11",
       "pin": "1234"
     }
     ```
   - **Behavior:** If `pin` matches the user's secret Duress PIN, returns HTTP 200 `{"status": "CANCELLED"}` but marks the database record as `is_duress = TRUE` and escalates priority to control room dispatchers.

3. `WebSocket /ws/v1/telemetry/{incident_id}`
   - Real-time uplink of client GPS breadcrumbs and downlink of incoming responder proximity updates.

4. `FCM High-Priority Dispatch Payload`
   ```json
   {
     "to": "<FCM_REGISTRATION_TOKEN>",
     "priority": "high",
     "android": {
       "priority": "HIGH",
       "ttl": "60s"
     },
     "data": {
       "type": "EMERGENCY_DISPATCH",
       "incident_id": "8e3c1b6d-74d2-49cf-939e-2f5a8cb51f11",
       "lat": "12.971598",
       "lon": "77.594566",
       "target_radius_m": "500",
       "timestamp": "1728123456789"
     }
   }
   ```

---

## 7. Phase-Wise Milestone Roadmap

| Milestone | Phase Focus | Key Deliverables Planned | Target Exit Criteria |
| :--- | :--- | :--- | :--- |
| **M1: Core Protocol & Engine** | Architecture & POC | • PostgreSQL + PostGIS schema & migrations<br>• Redis GEO radius query benchmark harness<br>• FastAPI / Go ingestion API spec & prototype | Server spatial query latency under 50ms for 1,000 active nodes. |
| **M2: Mobile State Engine** | Android Lifecycle | • Foreground Service state machine<br>• Background wake-up via FCM Data Payloads<br>• Rolling AES-256 circular audio buffer & WorkManager sync | Foreground service survives aggressive OS battery management (Doze/OEM killers). |
| **M3: Hardware Interface** | Peripheral Link | • BLE trigger custom GATT profile<br>• Firmware power profiling on nRF52840 / ESP32-C3<br>• Android BLE scan filter integration | Button depression wakes phone app and triggers payload within 500ms from pocket. |
| **M4: Closed-Loop Pilot** | Bounded Deployment | • Web-based Desktop Control Room dashboard<br>• Provisioning 10–15 test sanctuaries/guards in pilot campus zone<br>• End-to-end simulation runs | End-to-end alert-to-dashboard dispatch latency under 3 seconds. |

---

## 8. Risk Matrix, Edge Cases & Planned Mitigations

| Risk / Edge Case | Impact | Engineering Mitigation |
| :--- | :--- | :--- |
| **Accidental Pocket Triggers** | High (Fatigues responders, creates false alarms) | 5-second countdown with distinct vibration cadence and single-swipe abort before broadcast. |
| **Attacker Coercion / Phone Seizure** | Critical (Forced cancellation under duress) | **Duress PIN:** Inputting a designated decoy PIN displays standard "Emergency Cancelled" UI, but silently flags the backend `is_duress = true`, locking in active audio streaming and silent police routing. |
| **Network Dead Zones (No Data)** | High (Inability to reach API) | Automatic cellular failover to **Encrypted SMS Relay** carrying base64-encoded, compressed coordinate strings directly to inbound SMS gateways (e.g., Twilio/AWS SNS webhook). |
| **Aggressive OS Background Killers** | High (Service terminated by Android OEM optimizations) | Foreground service with persistent high-priority notification, proper battery optimization exemption (`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`), and WorkManager scheduled keep-alive. |
| **Bystander Apathy / Crowdsource Noise** | Medium | Bounded pilot strictly targeting vetted sanctuaries (pharmacies, security posts, wardens), eliminating unauthenticated public broadcasts. |

---

## 9. Next Phase Backlog (Post-Pilot / Future Hardening)

* **Auth & Offline PIN Security:** Refresh tokens, server-side user/token revocation, and an encrypted offline PIN verifier so queued SOS incidents can be cancelled cleanly without network access.
* **Offline Audit Fidelity:** Mark late-flushed offline SOS triggers with their original client-side trigger timestamp on the backend (separating trigger time from sync arrival time).
* **Tier-2 & Hardware Scope (Deferred):** Witness/peer alerts, Walk With Me, 112 integration, heatmap analytics, BLE fob trigger, false-alarm controls, full DPDP compliance, and Hindi support.
