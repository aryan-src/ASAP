"""
Seed campus definitions and Safe Havens from JSON files under backend/data/campuses/.

Usage:
    python -m backend.scripts.seed_campus
    python -m backend.scripts.seed_campus --file backend/data/campuses/lpu.json
    python -m backend.scripts.seed_campus --allow-placeholders

Validates JSON payloads and refuses to seed if any 0.0 coordinate or TODO
placeholder remains, unless --allow-placeholders is explicitly passed.
Clears stale Redis keys (sanctuaries:<campus_id> and legacy 'sanctuaries') before
seeding active sanctuaries for each campus.
"""

import argparse
import json
from pathlib import Path
import sys
from typing import Any, Dict, List, Optional, Tuple

from backend import auth, db, redis_geo
from backend.env_loader import load_backend_env

DEFAULT_CAMPUS_DATA_DIR = Path(__file__).resolve().parent.parent / "data" / "campuses"


class PlaceholderDataError(RuntimeError):
    """Raised when campus data contains unedited 0.0 or TODO placeholders."""


def _has_todo(value: Any) -> bool:
    return isinstance(value, str) and "todo" in value.lower()


def _is_zero_coord(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and float(value) == 0.0


def find_campus_placeholders(
    campus_data: Dict[str, Any],
    sanctuaries: Optional[List[Dict[str, Any]]] = None,
) -> List[str]:
    """Return human-readable descriptions of any 0.0 coordinate or TODO placeholder fields."""
    issues: List[str] = []
    cid = str(campus_data.get("campus_id") or campus_data.get("id") or "<unknown>")

    if not campus_data.get("name") or _has_todo(campus_data.get("name")):
        issues.append(f"{cid}.name: contains placeholder ({campus_data.get('name')!r})")
    if _has_todo(cid):
        issues.append(f"{cid}.campus_id: contains placeholder ({cid!r})")
    if _is_zero_coord(campus_data.get("center_lat")):
        issues.append(f"{cid}.center_lat: is 0.0 placeholder")
    if _is_zero_coord(campus_data.get("center_lon")):
        issues.append(f"{cid}.center_lon: is 0.0 placeholder")

    haven_list = sanctuaries if sanctuaries is not None else campus_data.get("sanctuaries", [])
    if not haven_list:
        issues.append(f"{cid}.sanctuaries: list is empty")

    for idx, haven in enumerate(haven_list):
        sid = haven.get("id") or f"sanctuaries[{idx}]"
        if not haven.get("id") or _has_todo(haven.get("id")):
            issues.append(f"{cid}.{sid}.id: contains placeholder ({haven.get('id')!r})")
        if not haven.get("name") or _has_todo(haven.get("name")):
            issues.append(f"{cid}.{sid}.name: contains placeholder ({haven.get('name')!r})")
        if not haven.get("type") or _has_todo(haven.get("type")):
            issues.append(f"{cid}.{sid}.type: contains placeholder ({haven.get('type')!r})")
        if _is_zero_coord(haven.get("latitude")):
            issues.append(f"{cid}.{sid}.latitude: is 0.0 placeholder")
        if _is_zero_coord(haven.get("longitude")):
            issues.append(f"{cid}.{sid}.longitude: is 0.0 placeholder")
        phone = haven.get("contact_phone")
        if not phone or _has_todo(phone):
            issues.append(f"{cid}.{sid}.contact_phone: missing or contains TODO placeholder ({phone!r})")

    return issues


def parse_and_validate_campus_file(path: Path) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
    """Load one campus JSON file and normalize its campus and sanctuary records."""
    if not path.exists():
        raise FileNotFoundError(f"Campus JSON file not found: {path}")

    with path.open("r", encoding="utf-8") as handle:
        raw = json.load(handle)

    if not isinstance(raw, dict):
        raise ValueError(f"{path}: top-level JSON value must be an object")

    campus_id = str(raw.get("campus_id") or "").strip()
    if not campus_id:
        raise ValueError(f"{path}: 'campus_id' is required")

    name = str(raw.get("name") or "").strip()
    if not name:
        raise ValueError(f"{path}: 'name' is required")

    for field in ("center_lat", "center_lon", "radius_m"):
        val = raw.get(field)
        if not isinstance(val, (int, float)) or isinstance(val, bool):
            raise ValueError(f"{path}: '{field}' must be a number")

    center_lat = float(raw["center_lat"])
    center_lon = float(raw["center_lon"])
    radius_m = float(raw["radius_m"])
    min_radius_raw = raw.get("min_radius_m", 0.0)
    if not isinstance(min_radius_raw, (int, float)) or isinstance(min_radius_raw, bool):
        raise ValueError(f"{path}: 'min_radius_m' must be a number")
    min_radius_m = float(min_radius_raw)

    if not (-90.0 <= center_lat <= 90.0):
        raise ValueError(f"{path}: center_lat out of range [-90, 90]")
    if not (-180.0 <= center_lon <= 180.0):
        raise ValueError(f"{path}: center_lon out of range [-180, 180]")
    if radius_m <= 0.0:
        raise ValueError(f"{path}: radius_m must be > 0")
    if min_radius_m < 0.0 or min_radius_m >= radius_m:
        raise ValueError(f"{path}: min_radius_m must satisfy 0 <= min_radius_m < radius_m")

    raw_sanctuaries = raw.get("sanctuaries")
    if not isinstance(raw_sanctuaries, list):
        raise ValueError(f"{path}: 'sanctuaries' must be a JSON array")

    campus_record: Dict[str, Any] = {
        "id": campus_id,
        "name": name,
        "center_lat": center_lat,
        "center_lon": center_lon,
        "radius_m": radius_m,
        "min_radius_m": min_radius_m,
        "is_active": bool(raw.get("is_active", True)),
    }

    normalized_sanctuaries: List[Dict[str, Any]] = []
    seen_ids = set()
    for idx, entry in enumerate(raw_sanctuaries):
        if not isinstance(entry, dict):
            raise ValueError(f"{path}: sanctuaries[{idx}] must be an object")
        sid = str(entry.get("id") or "").strip()
        if not sid:
            raise ValueError(f"{path}: sanctuaries[{idx}].id is required")
        if sid in seen_ids:
            raise ValueError(f"{path}: duplicate sanctuary id '{sid}'")
        seen_ids.add(sid)

        sname = str(entry.get("name") or "").strip()
        stype = str(entry.get("type") or "security_post").strip() or "security_post"
        lat = entry.get("latitude")
        lon = entry.get("longitude")
        if not isinstance(lat, (int, float)) or isinstance(lat, bool):
            raise ValueError(f"{path}: sanctuaries[{idx}].latitude must be a number")
        if not isinstance(lon, (int, float)) or isinstance(lon, bool):
            raise ValueError(f"{path}: sanctuaries[{idx}].longitude must be a number")
        if not (-90.0 <= float(lat) <= 90.0):
            raise ValueError(f"{path}: sanctuaries[{idx}].latitude out of range [-90, 90]")
        if not (-180.0 <= float(lon) <= 180.0):
            raise ValueError(f"{path}: sanctuaries[{idx}].longitude out of range [-180, 180]")

        normalized_sanctuaries.append(
            {
                "id": sid,
                "campus_id": campus_id,
                "name": sname,
                "type": stype,
                "latitude": float(lat),
                "longitude": float(lon),
                "contact_phone": (
                    str(entry["contact_phone"]).strip()
                    if entry.get("contact_phone") is not None
                    else None
                ),
                "is_active": bool(entry.get("is_active", True)),
            }
        )

    return campus_record, normalized_sanctuaries


def seed_campuses(
    files: Optional[List[Path]] = None,
    allow_placeholders: bool = False,
    data_dir: Path = DEFAULT_CAMPUS_DATA_DIR,
) -> List[Dict[str, Any]]:
    """
    Validate and seed campus configurations + Safe Havens into Supabase and Redis GEO.
    Refuses any campus containing 0.0 or TODO placeholders unless allow_placeholders=True.
    """
    load_backend_env()

    if auth.is_test_mock_mode():
        raise RuntimeError("Refusing to run seed_campus while ASAP_USE_LOCAL_MOCK=1 is set.")
    if db.get_supabase_client() is None:
        raise RuntimeError(
            "Supabase is not configured. Set SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY first."
        )

    explicit_files = bool(files)
    target_files = list(files) if files else sorted(data_dir.glob("*.json"))
    if not target_files:
        if explicit_files:
            raise RuntimeError(f"No campus JSON files found in {data_dir}")
        print(f"[ASAP Seed] No campus JSON files found in {data_dir}; nothing to seed.")
        return []

    parsed_entries: List[Tuple[Path, Dict[str, Any], List[Dict[str, Any]]]] = []
    all_placeholder_issues: List[str] = []

    for path in target_files:
        if not explicit_files and path.name.endswith(".example.json"):
            print(f"[ASAP Seed] Skipping example template: {path.name}")
            continue

        campus_record, sanctuaries = parse_and_validate_campus_file(path)
        issues = find_campus_placeholders(
            {**campus_record, "campus_id": campus_record["id"]},
            sanctuaries,
        )
        if issues:
            if not explicit_files and not allow_placeholders:
                print(
                    f"[ASAP Seed] Skipping {path.name}: contains 0.0/TODO placeholders "
                    f"({len(issues)} field(s), e.g. {issues[0]}). "
                    "Fill real values or pass --file / --allow-placeholders."
                )
                continue
            all_placeholder_issues.extend(f"[{path.name}] {item}" for item in issues)
        parsed_entries.append((path, campus_record, sanctuaries))

    if all_placeholder_issues and not allow_placeholders:
        summary = "\n".join(f"  - {issue}" for issue in all_placeholder_issues)
        raise PlaceholderDataError(
            "Refusing to seed campus data containing 0.0 or TODO placeholders.\n"
            f"Missing / placeholder fields:\n{summary}\n"
            "Fill real values (or seed a single file with --file), or pass --allow-placeholders explicitly."
        )

    if all_placeholder_issues and allow_placeholders:
        print("[ASAP Seed] WARNING: --allow-placeholders passed; seeding placeholder values:", file=sys.stderr)
        for issue in all_placeholder_issues:
            print(f"  - {issue}", file=sys.stderr)

    if not parsed_entries:
        print("[ASAP Seed] No ready campus files to seed (all discovered files were skipped).")
        return []

    results: List[Dict[str, Any]] = []
    redis_client = redis_geo.get_redis_client()

    for path, campus_record, sanctuaries in parsed_entries:
        campus_id = campus_record["id"]
        db.upsert_campus(campus_record)
        sync_stats = db.sync_campus_sanctuaries(campus_id, sanctuaries)

        redis_deleted = 0
        redis_seeded = 0
        if redis_client is not None:
            redis_deleted = redis_geo.clear_campus_redis_keys(campus_id, client=redis_client)
            if campus_record.get("is_active", True):
                redis_seeded = redis_geo.seed_sanctuaries_redis(
                    campus_id=campus_id,
                    sanctuaries=sanctuaries,
                    client=redis_client,
                    replace=True,
                )

        results.append(
            {
                "campus_id": campus_id,
                "name": campus_record["name"],
                "file": str(path),
                "sanctuaries_upserted": sync_stats["upserted"],
                "sanctuaries_deactivated": sync_stats["deactivated"],
                "redis_keys_cleared": redis_deleted,
                "redis_seeded": redis_seeded,
            }
        )

    return results


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Seed ASAP campus configs and Safe Havens into Supabase and Redis GEO."
    )
    parser.add_argument(
        "--file",
        action="append",
        dest="files",
        help="Path to a specific campus JSON file (repeatable). Defaults to all files in backend/data/campuses/.",
    )
    parser.add_argument(
        "--allow-placeholders",
        action="store_true",
        help="Allow seeding files that still contain 0.0 coordinates or TODO placeholders.",
    )
    args = parser.parse_args(argv)

    file_paths = [Path(f) for f in args.files] if args.files else None
    try:
        outcomes = seed_campuses(
            files=file_paths,
            allow_placeholders=args.allow_placeholders,
        )
    except Exception as exc:
        print(f"[ASAP Seed] Error: {exc}", file=sys.stderr)
        return 1

    if not outcomes:
        print("[ASAP Seed] No campus files seeded.")
        return 0

    for entry in outcomes:
        print(
            f"[ASAP Seed] Campus '{entry['campus_id']}' ({entry['name']}): "
            f"upserted={entry['sanctuaries_upserted']}, "
            f"deactivated={entry['sanctuaries_deactivated']}, "
            f"redis_cleared={entry['redis_keys_cleared']}, "
            f"redis_seeded={entry['redis_seeded']}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
