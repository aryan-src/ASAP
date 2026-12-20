"""
Sentry error-tracking setup and strict PII / forensic scrubbing for Project ASAP.

Disabled cleanly when SENTRY_DSN is unset or empty.
When enabled, enforces zero default PII, zero HTTP request body capture, zero local
stack variables, and recursive scrubbing of tokens, credentials, audio links/paths,
and precise GPS coordinates before any event leaves the backend.
"""

from copy import deepcopy
import inspect
import logging
import os
import re
from typing import Any, Dict, Optional

import sentry_sdk
from sentry_sdk.consts import ClientConstructor

logger = logging.getLogger(__name__)

DEFAULT_TRACES_SAMPLE_RATE = 0.0
FILTERED_PLACEHOLDER = "[Filtered]"

_SENSITIVE_EXACT_KEYS = frozenset(
    {
        "authorization",
        "proxy-authorization",
        "cookie",
        "set-cookie",
        "x-api-key",
        "x-forwarded-for",
        "x-real-ip",
        "password",
        "password_hash",
        "pin",
        "real_pin",
        "duress_pin",
        "real_pin_hash",
        "duress_pin_hash",
        "access_token",
        "refresh_token",
        "token",
        "fcm_token",
        "signed_url",
        "signedurl",
        "jwt",
        "secret",
        "jwt_secret",
        "map_tile_key",
        "tile_url",
        "service_role_key",
        "supabase_service_role_key",
        "upstash_redis_url",
        "firebase_credentials_json",
        "audio",
        "audio_bytes",
        "audio_url",
        "audio_evidence",
        "storage_path",
        "file",
        "latitude",
        "longitude",
        "lat",
        "lon",
        "lng",
        "center_lat",
        "center_lon",
        "ip_address",
    }
)

_SENSITIVE_KEY_SUFFIXES = (
    "_password",
    "_pin",
    "_pin_hash",
    "_token",
    "_secret",
    "_key",
    "_lat",
    "_lon",
    "_lng",
)

_BEARER_RE = re.compile(r"(?i)\bBearer\s+[A-Za-z0-9\-._~+/]+=*")
_JWT_RE = re.compile(r"\beyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\b")
_SIGNED_URL_RE = re.compile(r"https?://[^\s'\"<>]*/storage/v1/object/sign/[^\s'\"<>]+", re.IGNORECASE)
_QUERY_SECRET_RE = re.compile(
    r"(?i)((?:^|[?&])(?:token|sig|signature|key|secret|password|pin|lat|lon|lng|latitude|longitude)=)([^&\s'\"<>]+)"
)
_KV_SECRET_RE = re.compile(
    r"(?i)\b(authorization|password|pin|real_pin|duress_pin|access_token|fcm_token|signed_url|latitude|longitude|lat|lon|lng)\b(\s*[:=]\s*)(?:'[^']*'|\"[^\"]*\"|[^\s,;}\]]+)"
)
_COORD_PAIR_RE = re.compile(r"[-+]?\d{1,3}\.\d{2,}\s*,\s*[-+]?\d{1,3}\.\d{2,}")
_PRECISE_COORD_FLOAT_RE = re.compile(r"(?<![\w.])[-+]?\d{1,3}\.\d{4,}(?![\w.])")

_sentry_enabled = False


def _is_sensitive_key(key: str) -> bool:
    lowered = key.strip().lower()
    if lowered in _SENSITIVE_EXACT_KEYS:
        return True
    if "password" in lowered or "signed_url" in lowered or "signedurl" in lowered:
        return True
    return any(lowered.endswith(sfx) for sfx in _SENSITIVE_KEY_SUFFIXES)


def scrub_string(value: str) -> str:
    """Redact tokens, passwords/PINs, signed URLs, and GPS coordinates from text."""
    text = _BEARER_RE.sub(f"Bearer {FILTERED_PLACEHOLDER}", value)
    text = _JWT_RE.sub(FILTERED_PLACEHOLDER, text)
    text = _SIGNED_URL_RE.sub(FILTERED_PLACEHOLDER, text)
    text = _QUERY_SECRET_RE.sub(rf"\1{FILTERED_PLACEHOLDER}", text)
    text = _KV_SECRET_RE.sub(rf"\1\2{FILTERED_PLACEHOLDER}", text)
    text = _COORD_PAIR_RE.sub(FILTERED_PLACEHOLDER, text)
    text = _PRECISE_COORD_FLOAT_RE.sub(FILTERED_PLACEHOLDER, text)
    return text


def _scrub_value(val: Any) -> Any:
    if isinstance(val, dict):
        cleaned: Dict[Any, Any] = {}
        for k, v in val.items():
            if isinstance(k, str) and _is_sensitive_key(k):
                cleaned[k] = FILTERED_PLACEHOLDER
            else:
                cleaned[k] = _scrub_value(v)
        return cleaned
    if isinstance(val, list):
        return [_scrub_value(item) for item in val]
    if isinstance(val, tuple):
        return [_scrub_value(item) for item in val]
    if isinstance(val, (bytes, bytearray)):
        return FILTERED_PLACEHOLDER
    if isinstance(val, str):
        return scrub_string(val)
    return val


def scrub_event(
    event: Dict[str, Any],
    hint: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """
    Sentry `before_send` hook: strips PII, request bodies, auth headers, tokens,
    passwords, PINs, audio evidence, and precise coordinates from an event payload.
    """
    sanitized = deepcopy(event)

    req = sanitized.get("request")
    if isinstance(req, dict):
        if "data" in req and req["data"] is not None:
            req["data"] = FILTERED_PLACEHOLDER
        if "cookies" in req and req["cookies"] is not None:
            req["cookies"] = FILTERED_PLACEHOLDER
        if isinstance(req.get("headers"), dict):
            scrubbed_headers: Dict[str, Any] = {}
            for hk, hv in req["headers"].items():
                if isinstance(hk, str) and _is_sensitive_key(hk):
                    scrubbed_headers[hk] = FILTERED_PLACEHOLDER
                else:
                    scrubbed_headers[hk] = _scrub_value(hv)
            req["headers"] = scrubbed_headers
        if isinstance(req.get("query_string"), str):
            req["query_string"] = scrub_string(req["query_string"])
        if isinstance(req.get("url"), str):
            req["url"] = scrub_string(req["url"])
        if isinstance(req.get("env"), dict):
            req["env"] = _scrub_value(req["env"])

    user = sanitized.get("user")
    if isinstance(user, dict):
        for pii_key in ("ip_address", "email", "username"):
            user.pop(pii_key, None)
        sanitized["user"] = _scrub_value(user)

    for section in ("extra", "contexts", "tags", "breadcrumbs", "exception", "threads", "spans", "logentry"):
        if section in sanitized:
            sanitized[section] = _scrub_value(sanitized[section])

    for str_field in ("message", "transaction"):
        if isinstance(sanitized.get(str_field), str):
            sanitized[str_field] = scrub_string(sanitized[str_field])

    return sanitized


def scrub_span(span: Dict[str, Any], hint: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    return scrub_event(span, hint)


def scrub_breadcrumb(
    crumb: Dict[str, Any],
    hint: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    return _scrub_value(deepcopy(crumb))


def parse_traces_sample_rate(raw_value: Optional[str]) -> float:
    cleaned = (raw_value or "").strip()
    if not cleaned:
        return DEFAULT_TRACES_SAMPLE_RATE
    try:
        parsed = float(cleaned)
    except ValueError:
        return DEFAULT_TRACES_SAMPLE_RATE
    if parsed < 0.0:
        return 0.0
    if parsed > 1.0:
        return 1.0
    return parsed


def is_sentry_enabled() -> bool:
    return _sentry_enabled


def _build_privacy_init_kwargs() -> Dict[str, Any]:
    """Build privacy options compatible with both sentry-sdk >=3.0 and 2.x."""
    supported = set(inspect.signature(ClientConstructor.__init__).parameters.keys())
    opts: Dict[str, Any] = {
        "max_request_body_size": "never",
    }

    if "data_collection" in supported:
        opts["data_collection"] = {
            "user_info": False,
            "cookies": {"mode": "off"},
            "http_headers": {
                "request": {
                    "mode": "denylist",
                    "terms": [
                        "authorization",
                        "proxy-authorization",
                        "cookie",
                        "set-cookie",
                        "x-forwarded-for",
                        "x-real-ip",
                        "x-api-key",
                    ],
                }
            },
            "http_bodies": [],
            "url_query_params": {"mode": "off"},
            "stack_frame_variables": False,
        }
    if "send_default_pii" in supported:
        opts["send_default_pii"] = False
    if "include_local_variables" in supported:
        opts["include_local_variables"] = False
    if "before_send_span" in supported:
        opts["before_send_span"] = scrub_span
    if "before_send_transaction" in supported:
        opts["before_send_transaction"] = scrub_event

    return {k: v for k, v in opts.items() if k in supported}


def init_sentry(
    dsn_override: Optional[str] = None,
    transport: Optional[Any] = None,
    before_send_hook: Optional[Any] = None,
) -> bool:
    """
    Initialize Sentry SDK if SENTRY_DSN is configured and non-empty.
    Returns True if initialized, False if disabled cleanly.
    """
    global _sentry_enabled

    dsn = (
        dsn_override
        if dsn_override is not None
        else os.getenv("SENTRY_DSN", "")
    ).strip()

    if not dsn or "your_sentry_dsn" in dsn or "examplePublicKey" in dsn:
        _sentry_enabled = False
        return False

    environment = (
        os.getenv("SENTRY_ENVIRONMENT", "").strip()
        or ("production" if os.getenv("RENDER") else "development")
    )
    release = (
        os.getenv("SENTRY_RELEASE", "").strip()
        or os.getenv("RENDER_GIT_COMMIT", "").strip()
        or None
    )
    traces_sample_rate = parse_traces_sample_rate(os.getenv("SENTRY_TRACES_SAMPLE_RATE"))

    init_kwargs: Dict[str, Any] = {
        "dsn": dsn,
        "environment": environment,
        "traces_sample_rate": traces_sample_rate,
        "before_send": before_send_hook or scrub_event,
        "before_breadcrumb": scrub_breadcrumb,
        **_build_privacy_init_kwargs(),
    }
    if release:
        init_kwargs["release"] = release
    if transport is not None:
        init_kwargs["transport"] = transport

    sentry_sdk.init(**init_kwargs)
    _sentry_enabled = True
    logger.info(
        "Sentry error tracking initialized (environment=%s, traces_sample_rate=%s).",
        environment,
        traces_sample_rate,
    )
    return True
