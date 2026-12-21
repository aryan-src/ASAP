-- ====================================================================
-- Project ASAP: Campus SOS Network Database Schema
-- Run this in the Supabase Dashboard -> SQL Editor -> Click 'Run'
-- ====================================================================

-- 1. CAMPUSES TABLE
CREATE TABLE IF NOT EXISTS campuses (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    center_lat FLOAT8 NOT NULL,
    center_lon FLOAT8 NOT NULL,
    radius_m FLOAT8 NOT NULL DEFAULT 500.0 CHECK (radius_m > 0),
    min_radius_m FLOAT8 NOT NULL DEFAULT 0.0 CHECK (min_radius_m >= 0),
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 2. USERS TABLE
CREATE TABLE IF NOT EXISTS users (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    campus_reg_id TEXT UNIQUE NOT NULL,
    full_name TEXT NOT NULL,
    role TEXT NOT NULL DEFAULT 'student' CHECK (role IN ('student', 'guard', 'admin', 'sanctuary_hub')),
    campus_id TEXT REFERENCES campuses(id),
    fcm_token TEXT,
    password_hash TEXT,
    real_pin_hash TEXT,
    duress_pin_hash TEXT,
    offline_pin_bundle TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- 3. SANCTUARIES (SAFE HAVENS) TABLE
CREATE TABLE IF NOT EXISTS sanctuaries (
    id TEXT PRIMARY KEY,
    campus_id TEXT REFERENCES campuses(id),
    name TEXT NOT NULL,
    type TEXT NOT NULL DEFAULT 'security_post',
    latitude FLOAT8 NOT NULL,
    longitude FLOAT8 NOT NULL,
    contact_phone TEXT,
    fcm_token TEXT,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- 4. INCIDENTS TABLE
CREATE TABLE IF NOT EXISTS incidents (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    client_sos_id TEXT,
    campus_id TEXT REFERENCES campuses(id),
    latitude FLOAT8,
    longitude FLOAT8,
    location_source TEXT CHECK (location_source IS NULL OR location_source IN ('live', 'last_known', 'unavailable')),
    location_status TEXT NOT NULL DEFAULT 'live' CHECK (location_status IN ('live', 'stale', 'unavailable')),
    location_age_seconds INT CHECK (location_age_seconds IS NULL OR location_age_seconds >= 0),
    location_accuracy_m FLOAT8 CHECK (location_accuracy_m IS NULL OR location_accuracy_m >= 0),
    battery_level INT,
    is_duress BOOLEAN DEFAULT FALSE,
    status TEXT NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE', 'DURESS_ACTIVE', 'CANCELLED', 'RESOLVED')),
    lifecycle_state TEXT NOT NULL DEFAULT 'triggered' CHECK (lifecycle_state IN ('triggered', 'acknowledged', 'responding', 'resolved')),
    acknowledged_by TEXT,
    acknowledged_at TIMESTAMPTZ,
    responding_by TEXT,
    responding_at TIMESTAMPTZ,
    resolved_by TEXT,
    resolved_at TIMESTAMPTZ,
    resolved_outcome TEXT CHECK (resolved_outcome IS NULL OR resolved_outcome IN ('handled', 'false_alarm', 'referred_112', 'other', 'student_cancelled')),
    resolved_note TEXT,
    visual_otp_color TEXT NOT NULL,
    visual_otp_code TEXT NOT NULL,
    nearest_sanctuary_id TEXT REFERENCES sanctuaries(id),
    created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_incidents_user_client_sos_id
    ON incidents(user_id, client_sos_id)
    WHERE client_sos_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS cancelled_client_sos (
    user_id TEXT NOT NULL,
    client_sos_id TEXT NOT NULL,
    cancelled_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (user_id, client_sos_id)
);

-- 5. INCIDENT EVENTS TABLE (Append-only lifecycle audit log)
CREATE TABLE IF NOT EXISTS incident_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    incident_id TEXT NOT NULL REFERENCES incidents(id) ON DELETE CASCADE,
    event_type TEXT NOT NULL CHECK (event_type IN ('triggered', 'acknowledged', 'responding', 'resolved', 'student_cancelled', 'duress_pin_entered')),
    actor_id TEXT NOT NULL,
    actor_role TEXT NOT NULL CHECK (actor_role IN ('student', 'guard', 'admin')),
    metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 6. AUDIO EVIDENCE TABLE (Rolling 30s clips with SHA-256 chain of custody)
CREATE TABLE IF NOT EXISTS audio_evidence (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    incident_id TEXT NOT NULL REFERENCES incidents(id) ON DELETE CASCADE,
    chunk_index INT NOT NULL,
    storage_path TEXT NOT NULL,
    sha256_hash TEXT NOT NULL,
    hash_verified BOOLEAN DEFAULT FALSE,
    recorded_at TIMESTAMPTZ DEFAULT NOW()
);

-- Indexes for lightning-fast queries
CREATE INDEX IF NOT EXISTS idx_incidents_status ON incidents(status);
CREATE INDEX IF NOT EXISTS idx_incidents_campus_status ON incidents(campus_id, status);
CREATE INDEX IF NOT EXISTS idx_incidents_campus_lifecycle ON incidents(campus_id, lifecycle_state);
CREATE INDEX IF NOT EXISTS idx_incident_events_incident_created ON incident_events(incident_id, created_at);
CREATE INDEX IF NOT EXISTS idx_sanctuaries_campus_active ON sanctuaries(campus_id, is_active);
CREATE INDEX IF NOT EXISTS idx_users_campus_role ON users(campus_id, role);
CREATE INDEX IF NOT EXISTS idx_audio_evidence_incident_id ON audio_evidence(incident_id);

-- ====================================================================
-- SEED DATA
-- 1. Campuses & Safe Havens:
--      python -m backend.scripts.seed_campus --file backend/data/campuses/<campus>.json
-- 2. Users (admin, guards, students):
--      SEED_CAMPUS_ID=<campus_id> python -m backend.scripts.seed_users
-- ====================================================================
