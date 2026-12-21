-- ============================================================================
-- Migration 002: Private Audio Storage (Object Paths Instead of Public URLs)
-- ============================================================================
-- DEPLOYMENT ORDER (IMPORTANT):
--   1. Export / back up the audio_evidence table first (Supabase Dashboard ->
--      Table Editor -> audio_evidence -> Export as CSV, or pg_dump).
--   2. Deploy this migration together with 001_auth.sql and the new backend code.
--   3. Switch the Supabase Storage bucket `sos-audio` to PRIVATE (public = false)
--      ONLY AFTER the new backend code is live so uploads and signed-URL reads
--      do not break mid-rollout.
-- ============================================================================

BEGIN;

-- 1. Add object storage path column
ALTER TABLE audio_evidence ADD COLUMN IF NOT EXISTS storage_path TEXT;

-- 2. Backfill storage_path from legacy public URLs in audio_url (if audio_url exists)
DO $$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM information_schema.columns
        WHERE table_schema = current_schema()
          AND table_name = 'audio_evidence'
          AND column_name = 'audio_url'
    ) THEN
        UPDATE audio_evidence
        SET storage_path = regexp_replace(
            split_part(audio_url, '?', 1),
            '^.*/sos-audio/',
            ''
        )
        WHERE storage_path IS NULL
          AND audio_url IS NOT NULL;
    END IF;
END $$;

-- 3. Drop legacy public URL column so no public URLs remain stored
ALTER TABLE audio_evidence DROP COLUMN IF EXISTS audio_url;

COMMIT;
