-- ============================================================================
-- Migration 003: Multi-Campus Configuration & Scoping
-- ============================================================================
-- DEPLOYMENT ORDER (IMPORTANT):
--   1. BEFORE running on live data, export backups of `users`, `sanctuaries`,
--      and `incidents` from Supabase Dashboard -> Table Editor -> Export CSV
--      (or via pg_dump).
--   2. Deploy this migration together with 001_auth.sql and
--      002_private_audio.sql alongside the Step 4 backend code.
--   3. Existing rows in `users`, `sanctuaries`, and `incidents` safely receive
--      `campus_id = NULL` (no rows are dropped or overwritten).
--      After migrating:
--        - Fill your real campus JSON under backend/data/campuses/ and run:
--            python -m backend.scripts.seed_campus --file backend/data/campuses/<campus>.json
--        - Run user provisioning (sets campus_id on seeded guards/students):
--            python -m backend.scripts.seed_users
--        - Optionally backfill legacy sanctuaries/incidents or non-seeded users
--          with an explicit UPDATE ... SET campus_id = '<campus_id>' WHERE campus_id IS NULL.
-- ============================================================================

BEGIN;

-- 1. Campuses configuration table (min_radius_m defaults to 0 so donut geofence stays disabled)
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

-- 2. Link sanctuaries, users, and incidents to campuses (nullable for safe live migration)
ALTER TABLE sanctuaries ADD COLUMN IF NOT EXISTS campus_id TEXT REFERENCES campuses(id);
ALTER TABLE users ADD COLUMN IF NOT EXISTS campus_id TEXT REFERENCES campuses(id);
ALTER TABLE incidents ADD COLUMN IF NOT EXISTS campus_id TEXT REFERENCES campuses(id);

-- 3. Campus lookup indexes
CREATE INDEX IF NOT EXISTS idx_sanctuaries_campus_active ON sanctuaries(campus_id, is_active);
CREATE INDEX IF NOT EXISTS idx_users_campus_role ON users(campus_id, role);
CREATE INDEX IF NOT EXISTS idx_incidents_campus_status ON incidents(campus_id, status);

COMMIT;
