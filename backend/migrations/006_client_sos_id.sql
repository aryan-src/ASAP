-- ============================================================================
-- Migration 006: Client Idempotency IDs, Cancel Tombstones & Offline PIN Bundles
-- ============================================================================
-- DEPLOYMENT ORDER & LIVE CHECKLIST:
--   1. Export backups of `users` and `incidents` before running on live data.
--   2. Run alongside migrations 001-005 and the updated backend code.
--   3. Keep RLS & GRANT parity matching `incidents` and `users`.
-- ============================================================================

BEGIN;

-- 1. Client-generated idempotency key on incidents (unique per student when set)
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS client_sos_id TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS idx_incidents_user_client_sos_id
    ON incidents(user_id, client_sos_id)
    WHERE client_sos_id IS NOT NULL;

-- 2. Salted PBKDF2 verifiers & PIN-wrapped offline capability bundle (no plaintext PIN)
ALTER TABLE users ADD COLUMN IF NOT EXISTS offline_pin_bundle TEXT;

-- 3. Tombstones for real-PIN offline/unconfirmed cancellations so delayed retries
--    cannot resurrect a cancelled alert (duress PIN NEVER inserts here).
CREATE TABLE IF NOT EXISTS cancelled_client_sos (
    user_id TEXT NOT NULL,
    client_sos_id TEXT NOT NULL,
    cancelled_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (user_id, client_sos_id)
);

-- 4. Match cancelled_client_sos RLS state to `incidents`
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
        EXECUTE 'ALTER TABLE cancelled_client_sos ENABLE ROW LEVEL SECURITY';
    ELSE
        EXECUTE 'ALTER TABLE cancelled_client_sos DISABLE ROW LEVEL SECURITY';
    END IF;
END $$;

-- 5. Grant privileges to service_role
GRANT USAGE ON SCHEMA public TO service_role;
GRANT ALL ON TABLE cancelled_client_sos TO service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
