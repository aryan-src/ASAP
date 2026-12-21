"""
Verification script for Sentry error tracking and PII scrubbing.

Usage:
    python -m backend.scripts.sentry_check

When SENTRY_DSN is configured, sends one controlled synthetic test event containing
fake sensitive fields (Bearer token, password, PIN, lat/lng coordinates, signed URL),
prints the exact post-scrub payload sent to Sentry, and flushes cleanly.
Does nothing when SENTRY_DSN is unset or empty.
"""

import json
import os
import sys
from typing import Any, Dict, List, Optional

import sentry_sdk

from backend.env_loader import load_backend_env
from backend import observability


def run_sentry_check(
    dsn_override: Optional[str] = None,
    transport: Optional[Any] = None,
) -> Optional[Dict[str, Any]]:
    """
    Initialize Sentry (no-op when SENTRY_DSN is empty), emit one synthetic event with
    fake secrets/coords to verify before_send scrubbing, and return the scrubbed event.
    """
    load_backend_env()

    captured_after_scrub: List[Dict[str, Any]] = []

    def _recording_before_send(
        event: Dict[str, Any],
        hint: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        scrubbed = observability.scrub_event(event, hint)
        captured_after_scrub.append(scrubbed)
        return scrubbed

    enabled = observability.init_sentry(
        dsn_override=dsn_override,
        transport=transport,
        before_send_hook=_recording_before_send,
    )
    if not enabled:
        return None

    with sentry_sdk.isolation_scope() as scope:
        scope.set_extra("password", "fake-check-password-999")
        scope.set_extra("pin", "4321")
        scope.set_extra("access_token", "fake.jwt.token.payload")
        scope.set_extra(
            "signed_url",
            "https://demo.supabase.co/storage/v1/object/sign/sos-audio/chunk_1.m4a?token=fake-secret",
        )
        scope.set_extra("latitude", 26.784113)
        scope.set_extra("longitude", 80.992029)
        scope.set_context(
            "check_headers",
            {"Authorization": "Bearer fake-bearer-token-xyz"},
        )
        sentry_sdk.capture_message(
            "ASAP Sentry scrubbing verification check "
            "(Authorization=Bearer fake-bearer-token-xyz, pin=4321, "
            "lat=26.784113, lon=80.992029)",
            level="info",
        )

    sentry_sdk.flush(timeout=5.0)
    return captured_after_scrub[-1] if captured_after_scrub else None


def main() -> int:
    load_backend_env()
    if not os.getenv("SENTRY_DSN", "").strip():
        print("[ASAP Sentry Check] SENTRY_DSN is empty; Sentry disabled, nothing sent.")
        return 0

    try:
        scrubbed_event = run_sentry_check()
    except Exception as exc:
        print(f"[ASAP Sentry Check] Failed: {exc}", file=sys.stderr)
        return 1

    if scrubbed_event is None:
        print("[ASAP Sentry Check] SENTRY_DSN is placeholder/disabled; nothing sent.")
        return 0

    print("[ASAP Sentry Check] Sent 1 scrubbed verification event. Post-scrub payload:")
    print(json.dumps(scrubbed_event, indent=2, default=str))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
