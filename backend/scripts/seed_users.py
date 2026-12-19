"""
Seed 1 admin, 3 guards (GRD_01..GRD_03), and 2 students (STU_101, STU_102) into Supabase.

Usage:
    python -m backend.scripts.seed_users

Passwords and PINs are read from environment variables (or backend/.env).
If any SEED_* variable is omitted, a random secret is generated and printed ONCE.
"""

import os
import secrets
import sys
from typing import Dict, List, Optional, Tuple

from backend import auth, db
from backend.env_loader import load_backend_env


def _read_or_generate_password(env_var: str) -> Tuple[str, bool]:
    raw = os.getenv(env_var, "").strip()
    if raw:
        return raw, False
    return secrets.token_urlsafe(12), True


def _read_or_generate_pin(env_var: str, disallow: Optional[str] = None) -> Tuple[str, bool]:
    raw = os.getenv(env_var, "").strip()
    if raw:
        if disallow is not None and raw == disallow:
            raise ValueError(f"{env_var} cannot match the other PIN for the same student.")
        return raw, False

    while True:
        pin = f"{secrets.randbelow(10000):04d}"
        if disallow is None or pin != disallow:
            return pin, True


def seed_users() -> List[Dict[str, str]]:
    load_backend_env()

    if auth.is_test_mock_mode():
        raise RuntimeError("Refusing to run seed_users while ASAP_USE_LOCAL_MOCK=1 is set.")
    if db.get_supabase_client() is None:
        raise RuntimeError(
            "Supabase is not configured. Set SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY first."
        )

    generated_notice: List[Dict[str, str]] = []

    specs = [
        {"campus_reg_id": "ADM_01", "full_name": "Campus Security Admin", "role": "admin", "pw_env": "SEED_ADMIN_PASSWORD"},
        {"campus_reg_id": "GRD_01", "full_name": "Campus Guard 01", "role": "guard", "pw_env": "SEED_GRD_01_PASSWORD"},
        {"campus_reg_id": "GRD_02", "full_name": "Campus Guard 02", "role": "guard", "pw_env": "SEED_GRD_02_PASSWORD"},
        {"campus_reg_id": "GRD_03", "full_name": "Campus Guard 03", "role": "guard", "pw_env": "SEED_GRD_03_PASSWORD"},
        {
            "campus_reg_id": "STU_101",
            "full_name": "Student 101",
            "role": "student",
            "pw_env": "SEED_STU_101_PASSWORD",
            "real_pin_env": "SEED_STU_101_REAL_PIN",
            "duress_pin_env": "SEED_STU_101_DURESS_PIN",
        },
        {
            "campus_reg_id": "STU_102",
            "full_name": "Student 102",
            "role": "student",
            "pw_env": "SEED_STU_102_PASSWORD",
            "real_pin_env": "SEED_STU_102_REAL_PIN",
            "duress_pin_env": "SEED_STU_102_DURESS_PIN",
        },
    ]

    for spec in specs:
        user_id = spec["campus_reg_id"]
        role = spec["role"]
        password, pw_generated = _read_or_generate_password(spec["pw_env"])
        password_hash = auth.hash_secret(password)

        real_pin_hash: Optional[str] = None
        duress_pin_hash: Optional[str] = None
        generated_entry: Dict[str, str] = {"user_id": user_id, "role": role}

        if pw_generated:
            generated_entry["password"] = password

        if role == "student":
            real_pin, real_gen = _read_or_generate_pin(spec["real_pin_env"])
            duress_pin, duress_gen = _read_or_generate_pin(
                spec["duress_pin_env"], disallow=real_pin
            )
            real_pin_hash = auth.hash_secret(real_pin)
            duress_pin_hash = auth.hash_secret(duress_pin)
            if real_gen:
                generated_entry["real_pin"] = real_pin
            if duress_gen:
                generated_entry["duress_pin"] = duress_pin

        db.upsert_user(
            campus_reg_id=user_id,
            full_name=spec["full_name"],
            role=role,
            password_hash=password_hash,
            real_pin_hash=real_pin_hash,
            duress_pin_hash=duress_pin_hash,
        )

        if len(generated_entry) > 2:
            generated_notice.append(generated_entry)

    return generated_notice


def main() -> int:
    try:
        generated = seed_users()
    except Exception as exc:
        print(f"[ASAP Seed] Error: {exc}", file=sys.stderr)
        return 1

    print("[ASAP Seed] Seeded 1 admin (ADM_01), 3 guards (GRD_01..GRD_03), and 2 students (STU_101, STU_102).")
    if generated:
        print("[ASAP Seed] Generated random credentials for unset SEED_* variables (shown ONCE):")
        for entry in generated:
            parts = [f"user_id={entry['user_id']}", f"role={entry['role']}"]
            for key in ("password", "real_pin", "duress_pin"):
                if key in entry:
                    parts.append(f"{key}={entry[key]}")
            print("  - " + ", ".join(parts))
    else:
        print("[ASAP Seed] All credentials loaded from environment variables.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
