-- ============================================================================
-- Migration 005: Incident Lifecycle States, Atomic Handler Ownership & Event Log
-- ============================================================================
-- DEPLOYMENT ORDER & LIVE CHECKLIST (IMPORTANT):
--   1. BEFORE running on live data, export backups of `incidents` from
--      Supabase Dashboard -> Table Editor -> Export as CSV (or via pg_dump).
--   2. Run this migration on DEV Supabase first alongside 001-004 and the
--      Step 8 backend code. Keep the SAME GRANTs, default privileges, RLS
--      parity, and `NOTIFY pgrst, 'reload schema'` when running on LIVE.
--   3. Existing `incidents` rows stay safe: active rows default to
--      `lifecycle_state = 'triggered'`, and already `RESOLVED`/`CANCELLED`
--      rows are backfilled to `lifecycle_state = 'resolved'`.
-- ============================================================================

BEGIN;

-- 1. Add responder lifecycle state, ownership/timestamps, and resolution fields
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS lifecycle_state TEXT NOT NULL DEFAULT 'triggered';
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS acknowledged_by TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS acknowledged_at TIMESTAMPTZ;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS responding_by TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS responding_at TIMESTAMPTZ;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolved_by TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolved_at TIMESTAMPTZ;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolved_outcome TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS resolved_note TEXT;

ALTER TABLE incidents DROP CONSTRAINT IF EXISTS incidents_lifecycle_state_check;
ALTER TABLE incidents ADD CONSTRAINT incidents_lifecycle_state_check
    CHECK (lifecycle_state IN ('triggered', 'acknowledged', 'responding', 'resolved'));

ALTER TABLE incidents DROP CONSTRAINT IF EXISTS incidents_resolved_outcome_check;
ALTER TABLE incidents ADD CONSTRAINT incidents_resolved_outcome_check
    CHECK (
        resolved_outcome IS NULL
        OR resolved_outcome IN (
            'handled',
            'false_alarm',
            'referred_112',
            'other',
            'student_cancelled'
        )
    );

-- Backfill already-finished legacy incidents to lifecycle_state = 'resolved'
UPDATE incidents
SET
    lifecycle_state = 'resolved',
    resolved_at = COALESCE(resolved_at, created_at)
WHERE status IN ('RESOLVED', 'CANCELLED')
  AND lifecycle_state <> 'resolved';

CREATE INDEX IF NOT EXISTS idx_incidents_campus_lifecycle
    ON incidents(campus_id, lifecycle_state);

-- 2. Append-only audit log of every incident lifecycle transition
CREATE TABLE IF NOT EXISTS incident_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    incident_id TEXT NOT NULL REFERENCES incidents(id) ON DELETE CASCADE,
    event_type TEXT NOT NULL CHECK (
        event_type IN (
            'triggered',
            'acknowledged',
            'responding',
            'resolved',
            'student_cancelled',
            'duress_pin_entered'
        )
    ),
    actor_id TEXT NOT NULL,
    actor_role TEXT NOT NULL CHECK (actor_role IN ('student', 'guard', 'admin')),
    metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_incident_events_incident_created
    ON incident_events(incident_id, created_at);

-- 3. Match incident_events RLS state to the existing `incidents` table
DO $$
DECLARE
    incidents_rls BOOLEAN;
BEGIN
    SELECT c.relrowsecurity INTO incidents_rls
    FROM pg_class c
    JOIN pg_namespace n ON c.relnamespace = n.oid
    WHERE c.relname = 'incidents'
      AND n.nspname = current_schema();

    IF COALESCE(incidents_rls, FALSE) THEN
        EXECUTE 'ALTER TABLE incident_events ENABLE ROW LEVEL SECURITY';
    ELSE
        EXECUTE 'ALTER TABLE incident_events DISABLE ROW LEVEL SECURITY';
    END IF;
END $$;

-- 4. Grant schema, table, sequence, and default privileges to service_role
GRANT USAGE ON SCHEMA public TO service_role;
GRANT ALL ON TABLE incident_events TO service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
GRANT USAGE, ALL ON ALL SEQUENCES IN SCHEMA public TO service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;

COMMIT;

NOTIFY pgrst, 'reload schema';
