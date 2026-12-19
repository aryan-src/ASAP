-- ============================================================================
-- Migration 001: Role-Based Auth, Hashed Passwords & Hashed Student PINs
-- ============================================================================
-- IMPORTANT: BEFORE RUNNING THIS MIGRATION ON LIVE DATA:
--   1. Open Supabase Dashboard -> Table Editor -> users -> Export as CSV
--      (or run pg_dump on the users table) so you have a full backup.
--   2. This migration drops the plaintext real_pin and duress_pin columns.
--      After running this migration, run backend/scripts/seed_users.py (or
--      re-provision user passwords and hashed PINs) before logging in.
-- ============================================================================

BEGIN;

-- 1. Update users.role CHECK constraint to allow 'admin' alongside existing roles
DO $$
DECLARE
    constraint_name TEXT;
BEGIN
    FOR constraint_name IN
        SELECT c.conname
        FROM pg_constraint c
        JOIN pg_class t ON c.conrelid = t.oid
        JOIN pg_namespace n ON t.relnamespace = n.oid
        WHERE t.relname = 'users'
          AND n.nspname = current_schema()
          AND c.contype = 'c'
          AND pg_get_constraintdef(c.oid) ILIKE '%role%'
    LOOP
        EXECUTE format('ALTER TABLE users DROP CONSTRAINT IF EXISTS %I', constraint_name);
    END LOOP;
END $$;

ALTER TABLE users DROP CONSTRAINT IF EXISTS users_role_check;
ALTER TABLE users
    ADD CONSTRAINT users_role_check
    CHECK (role IN ('student', 'guard', 'admin', 'sanctuary_hub'));

-- 2. Add hashed credential columns
ALTER TABLE users ADD COLUMN IF NOT EXISTS password_hash TEXT;
ALTER TABLE users ADD COLUMN IF NOT EXISTS real_pin_hash TEXT;
ALTER TABLE users ADD COLUMN IF NOT EXISTS duress_pin_hash TEXT;

-- 3. Remove plaintext PIN columns and hardcoded defaults
ALTER TABLE users DROP COLUMN IF EXISTS real_pin;
ALTER TABLE users DROP COLUMN IF EXISTS duress_pin;

COMMIT;
