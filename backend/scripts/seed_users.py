"""
Seed 1 admin, 3 guards (GRD_01..GRD_03), and 2 students (STU_101, STU_102) into Supabase.

Usage:
    SEED_CAMPUS_ID=lpu python -m backend.scripts.seed_users
    python -m backend.scripts.seed_users --campus-id lpu

Guards and students are assigned to SEED_CAMPUS_ID (must already be seeded via
`python -m backend.scripts.seed_campus`). Admin remains cross-campus (`campus_id=None`)
by default unless SEED_ADMIN_CAMPUS_ID is explicitly provided.
Passwords and PINs are read from environment variables (or backend/.env).
If any SEED_* secret is omitted, a random secret is generated and printed ONCE.
"""

import argparse
import os
import secrets
import sys
from typing import Dict, List, Optional, Tuple

from backend import auth, db
from backend.env_loader import load_backend_env
from backend.scripts.seed_campus import PlaceholderDataError, find_campus_placeholders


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


def seed_users(
    campus_id: Optional[str] = None,
    allow_placeholders: bool = False,
) -> List[Dict[str, str]]:
    load_backend_env()

    if auth.is_test_mock_mode():
        raise RuntimeError("Refusing to run seed_users while ASAP_USE_LOCAL_MOCK=1 is set.")
    if db.get_supabase_client() is None:
        raise RuntimeError(
            "Supabase is not configured. Set SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY first."
        )

    target_campus_id = (campus_id or os.getenv("SEED_CAMPUS_ID", "")).strip()
    if not target_campus_id:
        raise RuntimeError(
            "SEED_CAMPUS_ID is required (e.g. SEED_CAMPUS_ID=lpu). "
            "Set SEED_CAMPUS_ID or pass --campus-id."
        )

    campus = db.get_campus(target_campus_id)
    if campus is None:
        raise RuntimeError(
            f"Campus '{target_campus_id}' does not exist in Supabase. "
            f"Seed it first via: python -m backend.scripts.seed_campus --file backend/data/campuses/{target_campus_id}.json"
        )

    havens = list(db.get_sanctuaries_map(campus_id=target_campus_id, active_only=False).values())
    placeholder_issues = find_campus_placeholders(
        {**campus, "campus_id": target_campus_id},
        havens,
    )
    if placeholder_issues and not allow_placeholders:
        summary = "\n".join(f"  - {item}" for item in placeholder_issues)
        raise PlaceholderDataError(
            f"Refusing to seed users for campus '{target_campus_id}' because it still "
            f"contains 0.0 or TODO placeholders:\n{summary}\n"
            "Update the campus JSON and re-run seed_campus, or pass --allow-placeholders explicitly."
        )

    admin_campus_id = os.getenv("SEED_ADMIN_CAMPUS_ID", "").strip() or None
    if admin_campus_id and admin_campus_id != target_campus_id:
        if db.get_campus(admin_campus_id) is None:
            raise RuntimeError(f"SEED_ADMIN_CAMPUS_ID '{admin_campus_id}' does not exist in Supabase.")

    generated_notice: List[Dict[str, str]] = []

    specs = [
        {
            "campus_reg_id": "ADM_01",
            "full_name": "Campus Security Admin",
            "role": "admin",
            "campus_id": admin_campus_id,
            "pw_env": "SEED_ADMIN_PASSWORD",
        },
        {
            "campus_reg_id": "GRD_01",
            "full_name": "Campus Guard 01",
            "role": "guard",
            "campus_id": target_campus_id,
            "pw_env": "SEED_GRD_01_PASSWORD",
        },
        {
            "campus_reg_id": "GRD_02",
            "full_name": "Campus Guard 02",
            "role": "guard",
            "campus_id": target_campus_id,
            "pw_env": "SEED_GRD_02_PASSWORD",
        },
        {
            "campus_reg_id": "GRD_03",
            "full_name": "Campus Guard 03",
            "role": "guard",
            "campus_id": target_campus_id,
            "pw_env": "SEED_GRD_03_PASSWORD",
        },
        {
            "campus_reg_id": "STU_101",
            "full_name": "Student 101",
            "role": "student",
            "campus_id": target_campus_id,
            "pw_env": "SEED_STU_101_PASSWORD",
            "real_pin_env": "SEED_STU_101_REAL_PIN",
            "duress_pin_env": "SEED_STU_101_DURESS_PIN",
        },
        {
            "campus_reg_id": "STU_102",
            "full_name": "Student 102",
            "role": "student",
            "campus_id": target_campus_id,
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
        offline_pin_bundle: Optional[str] = None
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
            offline_pin_bundle = auth.build_offline_pin_bundle(
                user_id,
                real_pin=real_pin,
                duress_pin=duress_pin,
            )
            if real_gen:
                generated_entry["real_pin"] = real_pin
            if duress_gen:
                generated_entry["duress_pin"] = duress_pin

        db.upsert_user(
            campus_reg_id=user_id,
            full_name=spec["full_name"],
            role=role,
            campus_id=spec["campus_id"],
            password_hash=password_hash,
            real_pin_hash=real_pin_hash,
            duress_pin_hash=duress_pin_hash,
            offline_pin_bundle=offline_pin_bundle,
        )

        if len(generated_entry) > 2:
            generated_notice.append(generated_entry)

    return generated_notice


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Provision seeded admin, guard, and student accounts for an ASAP campus."
    )
    parser.add_argument(
        "--campus-id",
        default=None,
        help="Target campus ID for guards and students (defaults to SEED_CAMPUS_ID env var).",
    )
    parser.add_argument(
        "--allow-placeholders",
        action="store_true",
        help="Allow seeding users even if the campus still uses 0.0/TODO placeholders.",
    )
    args = parser.parse_args(argv)

    try:
        generated = seed_users(
            campus_id=args.campus_id,
            allow_placeholders=args.allow_placeholders,
        )
    except Exception as exc:
        print(f"[ASAP Seed] Error: {exc}", file=sys.stderr)
        return 1

    resolved_campus = (args.campus_id or os.getenv("SEED_CAMPUS_ID", "")).strip()
    print(
        f"[ASAP Seed] Seeded 1 cross-campus admin (ADM_01), 3 guards (GRD_01..GRD_03), "
        f"and 2 students (STU_101, STU_102) for campus '{resolved_campus}'."
    )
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
