-- ============================================================================
-- Migration 004: Honest SOS Location Metadata (Nullable Coords + Freshness)
-- ============================================================================
-- DEPLOYMENT ORDER (IMPORTANT):
--   1. BEFORE running on live data, export a backup of `incidents` from
--      Supabase Dashboard -> Table Editor -> Export CSV (or via pg_dump).
--   2. Deploy this migration together with 001_auth.sql, 002_private_audio.sql,
--      and 003_campus.sql alongside the updated backend code.
--   3. Existing `incidents` rows remain untouched and safely default to
--      `location_status = 'live'` with nullable metadata columns.
-- ============================================================================

BEGIN;

-- 1. Allow NULL coordinates when GPS is unavailable (never substitute fake or (0,0) coords)
ALTER TABLE incidents ALTER COLUMN latitude DROP NOT NULL;
ALTER TABLE incidents ALTER COLUMN longitude DROP NOT NULL;

-- 2. Add location provenance, server-computed freshness status, age, and accuracy
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS location_source TEXT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS location_status TEXT NOT NULL DEFAULT 'live';
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS location_age_seconds INT;
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS location_accuracy_m FLOAT8;

-- 3. Idempotent constraints on status, source, age, and accuracy
ALTER TABLE incidents DROP CONSTRAINT IF EXISTS incidents_location_status_check;
ALTER TABLE incidents ADD CONSTRAINT incidents_location_status_check
    CHECK (location_status IN ('live', 'stale', 'unavailable'));

ALTER TABLE incidents DROP CONSTRAINT IF EXISTS incidents_location_source_check;
ALTER TABLE incidents ADD CONSTRAINT incidents_location_source_check
    CHECK (location_source IS NULL OR location_source IN ('live', 'last_known', 'unavailable'));

ALTER TABLE incidents DROP CONSTRAINT IF EXISTS incidents_location_age_check;
ALTER TABLE incidents ADD CONSTRAINT incidents_location_age_check
    CHECK (location_age_seconds IS NULL OR location_age_seconds >= 0);

ALTER TABLE incidents DROP CONSTRAINT IF EXISTS incidents_location_accuracy_check;
ALTER TABLE incidents ADD CONSTRAINT incidents_location_accuracy_check
    CHECK (location_accuracy_m IS NULL OR location_accuracy_m >= 0);

COMMIT;
