-- ====================================================================
-- Project ASAP: Campus SOS Network Database Schema
-- Run this in the Supabase Dashboard -> SQL Editor -> Click 'Run'
-- ====================================================================

-- 1. USERS TABLE
CREATE TABLE IF NOT EXISTS users (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    campus_reg_id TEXT UNIQUE NOT NULL,
    full_name TEXT NOT NULL,
    role TEXT NOT NULL DEFAULT 'student' CHECK (role IN ('student', 'guard', 'sanctuary_hub')),
    fcm_token TEXT,
    real_pin TEXT DEFAULT '1234',
    duress_pin TEXT DEFAULT '9999',
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- 2. SANCTUARIES (SAFE HAVENS) TABLE
CREATE TABLE IF NOT EXISTS sanctuaries (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    type TEXT NOT NULL DEFAULT 'security_post',
    latitude FLOAT8 NOT NULL,
    longitude FLOAT8 NOT NULL,
    contact_phone TEXT,
    fcm_token TEXT,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- 3. INCIDENTS TABLE
CREATE TABLE IF NOT EXISTS incidents (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    latitude FLOAT8 NOT NULL,
    longitude FLOAT8 NOT NULL,
    battery_level INT,
    is_duress BOOLEAN DEFAULT FALSE,
    status TEXT NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE', 'DURESS_ACTIVE', 'CANCELLED', 'RESOLVED')),
    visual_otp_color TEXT NOT NULL,
    visual_otp_code TEXT NOT NULL,
    nearest_sanctuary_id TEXT REFERENCES sanctuaries(id),
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- 4. AUDIO EVIDENCE TABLE (Rolling 30s clips with SHA-256 chain of custody)
CREATE TABLE IF NOT EXISTS audio_evidence (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    incident_id TEXT NOT NULL REFERENCES incidents(id) ON DELETE CASCADE,
    chunk_index INT NOT NULL,
    audio_url TEXT NOT NULL,
    sha256_hash TEXT NOT NULL,
    hash_verified BOOLEAN DEFAULT FALSE,
    recorded_at TIMESTAMPTZ DEFAULT NOW()
);

-- Indexes for lightning-fast queries
CREATE INDEX IF NOT EXISTS idx_incidents_status ON incidents(status);
CREATE INDEX IF NOT EXISTS idx_audio_evidence_incident_id ON audio_evidence(incident_id);

-- ====================================================================
-- SEED DATA: 6 Standard Campus Benchmark Sanctuaries & 1 Demo Student
-- ====================================================================

INSERT INTO sanctuaries (id, name, type, latitude, longitude, contact_phone, is_active)
VALUES
    ('SANC_01', '24/7 Library Desk', 'study_hub', 26.513200, 80.233500, '+919876543210', true),
    ('SANC_02', 'Campus Health Center', 'medical', 26.511000, 80.231500, '+919876543211', true),
    ('SANC_03', 'Night Canteen', 'commercial', 26.514500, 80.234800, '+919876543212', true),
    ('SANC_04', 'Girls Hostel Security Booth', 'security_post', 26.515500, 80.231000, '+919876543213', true),
    ('SANC_05', 'Boys Hostel Security Gate', 'security_post', 26.509000, 80.236000, '+919876543214', true),
    ('SANC_06', 'Campus Main Gate Guardhouse', 'security_post', 26.518500, 80.238000, '+919876543215', true)
ON CONFLICT (id) DO UPDATE 
SET 
    name = EXCLUDED.name,
    type = EXCLUDED.type,
    latitude = EXCLUDED.latitude,
    longitude = EXCLUDED.longitude,
    contact_phone = EXCLUDED.contact_phone,
    is_active = EXCLUDED.is_active;

INSERT INTO users (campus_reg_id, full_name, role, real_pin, duress_pin)
VALUES ('STU_101', 'Student A', 'student', '1234', '9999')
ON CONFLICT (campus_reg_id) DO UPDATE
SET 
    full_name = EXCLUDED.full_name,
    role = EXCLUDED.role,
    real_pin = EXCLUDED.real_pin,
    duress_pin = EXCLUDED.duress_pin;
