-- ============================================================================
-- Migration 008: Auto-Escalation on Unacknowledged SOS & Escalation Audit Log
-- ============================================================================
-- DEPLOYMENT ORDER & LIVE CHECKLIST:
--   1. Back up `incidents` and `incident_events` before running.
--   2. Run in Supabase SQL Editor on dev/prod alongside Batch B backend code.
-- ============================================================================

BEGIN;

-- 1. Unacknowledged SOS escalation & late offline duress tracking on incidents
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS ack_deadline_at TIMESTAMPTZ;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS unacked_escalated_at TIMESTAMPTZ;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS duress_masked_guard_ids JSONB NOT NULL DEFAULT '[]'::jsonb;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS late_duress_reopened_at TIMESTAMPTZ;

-- Backfill deadline for any currently open unacknowledged incidents
UPDATE incidents
SET ack_deadline_at = COALESCE(created_at, NOW()) + INTERVAL '120 seconds'
WHERE lifecycle_state = 'triggered'
  AND status IN ('ACTIVE', 'DURESS_ACTIVE')
  AND ack_deadline_at IS NULL;

-- 2. Extend CHECK constraints for unacknowledged_timeout & ack_timeout_escalated
DO $$
DECLARE
    c_name TEXT;
BEGIN
    FOR c_name IN
        SELECT conname
        FROM pg_constraint
        WHERE conrelid = 'incidents'::regclass
          AND contype = 'c'
          AND pg_get_constraintdef(oid) ILIKE '%needs_admin_review_reason%'
    LOOP
        EXECUTE format('ALTER TABLE incidents DROP CONSTRAINT IF EXISTS %I', c_name);
    END LOOP;

    FOR c_name IN
        SELECT conname
        FROM pg_constraint
        WHERE conrelid = 'incident_events'::regclass
          AND contype = 'c'
          AND pg_get_constraintdef(oid) ILIKE '%event_type%'
    LOOP
        EXECUTE format('ALTER TABLE incident_events DROP CONSTRAINT IF EXISTS %I', c_name);
    END LOOP;
END $$;

ALTER TABLE incidents
    ADD CONSTRAINT incidents_needs_admin_review_reason_check
    CHECK (
        needs_admin_review_reason IS NULL
        OR needs_admin_review_reason IN (
            'rejected_by_student',
            'timeout',
            'unacknowledged_timeout',
            'late_offline_duress'
        )
    );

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
            'ack_timeout_escalated',
            'needs_admin_review_flagged',
            'admin_closed',
            'resolved',
            'student_cancelled',
            'duress_pin_entered'
        )
    );

-- 3. Partial index for restart-safe unacknowledged escalation sweeps
CREATE INDEX IF NOT EXISTS idx_incidents_unacked_ack_deadline
    ON incidents(ack_deadline_at)
    WHERE lifecycle_state = 'triggered'
      AND unacked_escalated_at IS NULL
      AND status IN ('ACTIVE', 'DURESS_ACTIVE');

-- 4. Maintain service_role grants and reload PostgREST schema cache
GRANT USAGE ON SCHEMA public TO service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
