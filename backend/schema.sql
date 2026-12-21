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
    resolved_outcome TEXT CHECK (resolved_outcome IS NULL OR resolved_outcome IN ('handled', 'false_alarm', 'referred_112', 'other', 'student_cancelled', 'admin_closed')),
    resolved_note TEXT,
    resolve_request_status TEXT NOT NULL DEFAULT 'none' CHECK (resolve_request_status IN ('none', 'pending', 'confirmed', 'rejected', 'timed_out')),
    resolve_requested_by TEXT,
    resolve_requested_at TIMESTAMPTZ,
    resolve_request_expires_at TIMESTAMPTZ,
    resolve_requested_outcome TEXT CHECK (resolve_requested_outcome IS NULL OR resolve_requested_outcome IN ('handled', 'false_alarm', 'referred_112', 'other')),
    resolve_requested_note TEXT,
    resolve_responded_at TIMESTAMPTZ,
    needs_admin_review BOOLEAN NOT NULL DEFAULT FALSE,
    needs_admin_review_reason TEXT CHECK (needs_admin_review_reason IS NULL OR needs_admin_review_reason IN ('rejected_by_student', 'timeout', 'unacknowledged_timeout', 'late_offline_duress')),
    needs_admin_review_at TIMESTAMPTZ,
    ack_deadline_at TIMESTAMPTZ,
    unacked_escalated_at TIMESTAMPTZ,
    admin_closed_by TEXT,
    admin_closed_at TIMESTAMPTZ,
    admin_close_reason TEXT,
    duress_masked_for_guard TEXT,
    duress_masked_guard_ids JSONB NOT NULL DEFAULT '[]'::jsonb,
    duress_masked_at TIMESTAMPTZ,
    duress_masked_outcome TEXT CHECK (duress_masked_outcome IS NULL OR duress_masked_outcome IN ('handled', 'false_alarm', 'referred_112', 'other', 'student_cancelled')),
    late_duress_reopened_at TIMESTAMPTZ,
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
    event_type TEXT NOT NULL CHECK (
        event_type IN (
            'triggered',
            'acknowledged',
            'responding',
            'resolve_requested',
            'resolve_request_confirmed',
            'resolve_request_rejected',
            'resolve_request_timed_out',
            'ack_timeout_escalated',
            'needs_admin_review_flagged',
            'admin_closed',
            'resolved',
            'student_cancelled',
            'duress_pin_entered'
        )
    ),
    actor_id TEXT NOT NULL,
    actor_role TEXT NOT NULL CHECK (actor_role IN ('student', 'guard', 'admin', 'system')),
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

-- Append-only / immutability protection (compatible with cascade deletes, TRUNCATE, and asap.allow_cleanup)
CREATE OR REPLACE FUNCTION prevent_evidence_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF current_setting('asap.allow_cleanup', true) = 'on' THEN
        IF TG_OP = 'UPDATE' THEN
            RETURN NEW;
        END IF;
        RETURN OLD;
    END IF;

    IF TG_OP = 'DELETE' AND NOT EXISTS (
        SELECT 1 FROM incidents WHERE id = OLD.incident_id
    ) THEN
        RETURN OLD;
    END IF;

    RAISE EXCEPTION '% is append-only / immutable (% blocked)', TG_TABLE_NAME, TG_OP
        USING ERRCODE = '42501';
END;
$$;

DROP TRIGGER IF EXISTS trg_incident_events_immutable ON incident_events;
CREATE TRIGGER trg_incident_events_immutable
    BEFORE UPDATE OR DELETE ON incident_events
    FOR EACH ROW
    EXECUTE FUNCTION prevent_evidence_mutation();

DROP TRIGGER IF EXISTS trg_audio_evidence_immutable ON audio_evidence;
CREATE TRIGGER trg_audio_evidence_immutable
    BEFORE UPDATE OR DELETE ON audio_evidence
    FOR EACH ROW
    EXECUTE FUNCTION prevent_evidence_mutation();

-- Indexes for lightning-fast queries
CREATE INDEX IF NOT EXISTS idx_incidents_status ON incidents(status);
CREATE INDEX IF NOT EXISTS idx_incidents_campus_status ON incidents(campus_id, status);
CREATE INDEX IF NOT EXISTS idx_incidents_campus_lifecycle ON incidents(campus_id, lifecycle_state);
CREATE INDEX IF NOT EXISTS idx_incidents_pending_resolve_expires
    ON incidents(resolve_request_expires_at)
    WHERE resolve_request_status = 'pending' AND status = 'ACTIVE';
CREATE INDEX IF NOT EXISTS idx_incidents_needs_admin_review
    ON incidents(campus_id, needs_admin_review)
    WHERE status IN ('ACTIVE', 'DURESS_ACTIVE');
CREATE INDEX IF NOT EXISTS idx_incidents_unacked_ack_deadline
    ON incidents(ack_deadline_at)
    WHERE lifecycle_state = 'triggered'
      AND unacked_escalated_at IS NULL
      AND status IN ('ACTIVE', 'DURESS_ACTIVE');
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
