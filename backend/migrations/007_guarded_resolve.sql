-- ============================================================================
-- Migration 007: Guarded Resolve Workflow, Admin Review, Duress Masking & Evidence Immutability
-- ============================================================================
-- DEPLOYMENT ORDER & LIVE CHECKLIST:
--   1. Back up `incidents`, `incident_events`, and `audio_evidence` before running.
--   2. Run in Supabase SQL Editor on dev/prod alongside updated backend code.
--   3. Preserves reseeding (`seed_campus`, `seed_users`) and dev cleanup:
--      - `TRUNCATE incidents CASCADE` does not fire row-level triggers.
--      - `DELETE FROM incidents WHERE ...` cascades via FK after parent deletion.
--      - Explicit maintenance can use `SET LOCAL asap.allow_cleanup = 'on'`.
-- ============================================================================

BEGIN;

-- 1. Resolve-request, admin-review, admin-closure, and requester-duress-mask columns on incidents
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolve_request_status TEXT NOT NULL DEFAULT 'none';
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolve_requested_by TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolve_requested_at TIMESTAMPTZ;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolve_request_expires_at TIMESTAMPTZ;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolve_requested_outcome TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolve_requested_note TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolve_responded_at TIMESTAMPTZ;

ALTER TABLE incidents ADD COLUMN IF NOT EXISTS needs_admin_review BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS needs_admin_review_reason TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS needs_admin_review_at TIMESTAMPTZ;

ALTER TABLE incidents ADD COLUMN IF NOT EXISTS admin_closed_by TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS admin_closed_at TIMESTAMPTZ;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS admin_close_reason TEXT;

ALTER TABLE incidents ADD COLUMN IF NOT EXISTS duress_masked_for_guard TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS duress_masked_at TIMESTAMPTZ;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS duress_masked_outcome TEXT;

-- 2. Safely refresh CHECK constraints on `incidents` and `incident_events`
DO $$
DECLARE
    c_name TEXT;
BEGIN
    FOR c_name IN
        SELECT conname
        FROM pg_constraint
        WHERE conrelid = 'incidents'::regclass
          AND contype = 'c'
          AND (
              pg_get_constraintdef(oid) ILIKE '%resolved_outcome%'
              OR pg_get_constraintdef(oid) ILIKE '%resolve_request_status%'
              OR pg_get_constraintdef(oid) ILIKE '%resolve_requested_outcome%'
              OR pg_get_constraintdef(oid) ILIKE '%needs_admin_review_reason%'
              OR pg_get_constraintdef(oid) ILIKE '%duress_masked_outcome%'
          )
    LOOP
        EXECUTE format('ALTER TABLE incidents DROP CONSTRAINT IF EXISTS %I', c_name);
    END LOOP;

    FOR c_name IN
        SELECT conname
        FROM pg_constraint
        WHERE conrelid = 'incident_events'::regclass
          AND contype = 'c'
          AND (
              pg_get_constraintdef(oid) ILIKE '%event_type%'
              OR pg_get_constraintdef(oid) ILIKE '%actor_role%'
          )
    LOOP
        EXECUTE format('ALTER TABLE incident_events DROP CONSTRAINT IF EXISTS %I', c_name);
    END LOOP;
END $$;

ALTER TABLE incidents
    ADD CONSTRAINT incidents_resolve_request_status_check
    CHECK (resolve_request_status IN ('none', 'pending', 'confirmed', 'rejected', 'timed_out'));

ALTER TABLE incidents
    ADD CONSTRAINT incidents_resolve_requested_outcome_check
    CHECK (resolve_requested_outcome IS NULL OR resolve_requested_outcome IN ('handled', 'false_alarm', 'referred_112', 'other'));

ALTER TABLE incidents
    ADD CONSTRAINT incidents_needs_admin_review_reason_check
    CHECK (needs_admin_review_reason IS NULL OR needs_admin_review_reason IN ('rejected_by_student', 'timeout'));

ALTER TABLE incidents
    ADD CONSTRAINT incidents_resolved_outcome_check
    CHECK (resolved_outcome IS NULL OR resolved_outcome IN ('handled', 'false_alarm', 'referred_112', 'other', 'student_cancelled', 'admin_closed'));

ALTER TABLE incidents
    ADD CONSTRAINT incidents_duress_masked_outcome_check
    CHECK (duress_masked_outcome IS NULL OR duress_masked_outcome IN ('handled', 'false_alarm', 'referred_112', 'other', 'student_cancelled'));

ALTER TABLE incident_events
    ADD CONSTRAINT incident_events_event_type_check
    CHECK (
        event_type IN (
            'triggered',
            'acknowledged',
            'responding',
            'resolve_requested',
            'resolve_request_confirmed',
            'resolve_request_rejected',
            'resolve_request_timed_out',
            'needs_admin_review_flagged',
            'admin_closed',
            'resolved',
            'student_cancelled',
            'duress_pin_entered'
        )
    );

ALTER TABLE incident_events
    ADD CONSTRAINT incident_events_actor_role_check
    CHECK (actor_role IN ('student', 'guard', 'admin', 'system'));

-- 3. Indexes for deadline timeout sweeps & Needs Admin Review queues
CREATE INDEX IF NOT EXISTS idx_incidents_pending_resolve_expires
    ON incidents(resolve_request_expires_at)
    WHERE resolve_request_status = 'pending' AND status = 'ACTIVE';

CREATE INDEX IF NOT EXISTS idx_incidents_needs_admin_review
    ON incidents(campus_id, needs_admin_review)
    WHERE status IN ('ACTIVE', 'DURESS_ACTIVE');

-- 4. Immutability protection triggers for incident_events & audio_evidence
--    Allows: (a) DELETE cascade when parent incident row is deleted during cleanup,
--            (b) TRUNCATE (row triggers do not fire),
--            (c) explicit SET LOCAL asap.allow_cleanup = 'on'.
--    Blocks: direct DELETE or UPDATE against existing incidents' events or audio rows.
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

-- 5. Grant privileges to service_role and reload PostgREST schema cache
GRANT USAGE ON SCHEMA public TO service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
