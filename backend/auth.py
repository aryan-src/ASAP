import hashlib
import hmac
import ipaddress
import json
import os
import secrets
import threading
import time
from collections import defaultdict
from datetime import datetime, timedelta, timezone
from typing import Any, Callable, Dict, List, Optional, Tuple

import jwt
from argon2 import PasswordHasher
from argon2.exceptions import InvalidHashError, VerificationError, VerifyMismatchError
from fastapi import Depends, HTTPException, Request, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer

JWT_ALGORITHM = "HS256"
JWT_EXPIRY_HOURS = 12
DEFAULT_STUDENT_TOKEN_TTL_HOURS = 336
MIN_JWT_SECRET_LENGTH = 32
VALID_AUTH_ROLES = frozenset({"student", "guard", "admin"})

_TEST_MOCK_JWT_SECRET = "asap-local-mock-test-jwt-secret-32chars!"

# Tuned OWASP Argon2id parameters for a small Render instance (19 MiB RAM, ~15-25 ms/verify)
ARGON2_TIME_COST = 2
ARGON2_MEMORY_COST_KIB = 19456  # 19 MiB
ARGON2_PARALLELISM = 1
ARGON2_HASH_LEN = 32
ARGON2_SALT_LEN = 16

_password_hasher = PasswordHasher(
    time_cost=ARGON2_TIME_COST,
    memory_cost=ARGON2_MEMORY_COST_KIB,
    parallelism=ARGON2_PARALLELISM,
    hash_len=ARGON2_HASH_LEN,
    salt_len=ARGON2_SALT_LEN,
)

# Precomputed dummy hash so missing-user login checks run the same Argon2 work
_DUMMY_ARGON2_HASH = _password_hasher.hash("asap-dummy-timing-equalizer")

_bearer_scheme = HTTPBearer(auto_error=False)


def is_test_mock_mode() -> bool:
    return os.getenv("ASAP_USE_LOCAL_MOCK", "").strip().lower() in ("1", "true", "yes")


def is_mock_user_seeding_enabled() -> bool:
    return os.getenv("ASAP_MOCK_SEED_USERS", "").strip().lower() in ("1", "true", "yes")


def get_jwt_secret() -> str:
    """
    Return JWT_SECRET from environment and enforce >= 32 characters.
    In isolated ASAP_USE_LOCAL_MOCK test mode, falls back to a test-only secret
    when JWT_SECRET is unset (if JWT_SECRET IS set, its length is still checked).
    """
    secret = os.getenv("JWT_SECRET", "").strip()
    if not secret and is_test_mock_mode():
        return _TEST_MOCK_JWT_SECRET
    if len(secret) < MIN_JWT_SECRET_LENGTH:
        raise RuntimeError(
            f"JWT_SECRET must be configured and at least {MIN_JWT_SECRET_LENGTH} characters long."
        )
    return secret


def hash_secret(plain_value: str) -> str:
    """Hash a password or PIN with salted Argon2id."""
    return _password_hasher.hash(plain_value)


def verify_secret(stored_hash: Optional[str], candidate: str) -> bool:
    """
    Verify a password or PIN against an Argon2id hash in constant time.
    Always runs an Argon2 verify even when stored_hash is missing to equalize timing.
    """
    target = stored_hash if stored_hash else _DUMMY_ARGON2_HASH
    try:
        matched = _password_hasher.verify(target, candidate)
    except (VerifyMismatchError, VerificationError, InvalidHashError):
        return False
    return bool(stored_hash) and matched


def verify_student_pin(user_record: Optional[Dict[str, Any]], candidate_pin: str) -> Optional[str]:
    """
    Evaluate candidate_pin against both real_pin_hash and duress_pin_hash without
    short-circuiting early. Returns 'real', 'duress', or None.
    """
    if not user_record:
        verify_secret(None, candidate_pin)
        verify_secret(None, candidate_pin)
        return None

    real_match = verify_secret(user_record.get("real_pin_hash"), candidate_pin)
    duress_match = verify_secret(user_record.get("duress_pin_hash"), candidate_pin)

    if real_match:
        return "real"
    if duress_match:
        return "duress"
    return None


OFFLINE_PBKDF2_ITERATIONS = 10_000


def _derive_offline_slot(user_id: str, cap_nonce: str, kind: str, pin: str) -> Dict[str, str]:
    """Derive salted PBKDF2-HMAC-SHA256 verifier + PIN-masked capability secret (never stores plaintext PIN)."""
    salt = secrets.token_bytes(16)
    derived = hashlib.pbkdf2_hmac(
        "sha256",
        pin.encode("utf-8"),
        salt,
        OFFLINE_PBKDF2_ITERATIONS,
        dklen=64,
    )
    verifier = derived[:32]
    wrap_key = derived[32:]
    cap_secret = hmac.new(
        get_jwt_secret().encode("utf-8"),
        f"asap:offline_cap:{kind}:{user_id}:{cap_nonce}".encode("utf-8"),
        hashlib.sha256,
    ).digest()
    wrapped_cap = bytes(a ^ b for a, b in zip(cap_secret, wrap_key))
    return {
        "salt": salt.hex(),
        "verifier": verifier.hex(),
        "wrapped_cap": wrapped_cap.hex(),
    }


def build_offline_pin_bundle(
    user_id: str,
    *,
    real_pin: Optional[str] = None,
    duress_pin: Optional[str] = None,
    existing_bundle_json: Optional[str] = None,
) -> Optional[str]:
    """Build or merge a student's salted offline PIN verification bundle without storing plaintext PINs."""
    bundle: Dict[str, Any] = {
        "v": 1,
        "alg": "pbkdf2_sha256",
        "iter": OFFLINE_PBKDF2_ITERATIONS,
        "cap_nonce": secrets.token_hex(16),
    }
    if existing_bundle_json:
        try:
            parsed = json.loads(existing_bundle_json)
            if isinstance(parsed, dict) and isinstance(parsed.get("cap_nonce"), str) and parsed["cap_nonce"]:
                bundle["cap_nonce"] = parsed["cap_nonce"]
                for slot in ("real", "duress"):
                    if isinstance(parsed.get(slot), dict):
                        bundle[slot] = parsed[slot]
        except Exception:
            pass

    cap_nonce = str(bundle["cap_nonce"])
    if real_pin is not None:
        bundle["real"] = _derive_offline_slot(user_id, cap_nonce, "real", real_pin)
    if duress_pin is not None:
        bundle["duress"] = _derive_offline_slot(user_id, cap_nonce, "duress", duress_pin)

    if "real" not in bundle and "duress" not in bundle:
        return None
    return json.dumps(bundle, separators=(",", ":"))


def verify_offline_proof(
    user_record: Optional[Dict[str, Any]],
    *,
    student_id: str,
    target_id: str,
    proof: Dict[str, Any],
) -> Optional[str]:
    """
    Verify an offline-signed cancel/duress proof without needing the plaintext PIN.
    Returns 'real' or 'duress' on valid HMAC verification; None otherwise.
    """
    if not user_record:
        return None
    raw_bundle = user_record.get("offline_pin_bundle")
    if not raw_bundle:
        return None
    try:
        bundle = json.loads(raw_bundle) if isinstance(raw_bundle, str) else raw_bundle
    except Exception:
        return None
    if not isinstance(bundle, dict):
        return None

    cap_nonce = bundle.get("cap_nonce")
    action = proof.get("action")
    proof_target = proof.get("target_id")
    nonce = proof.get("nonce")
    issued_at = proof.get("issued_at")
    signature = proof.get("signature")
    if (
        not isinstance(cap_nonce, str)
        or not cap_nonce
        or proof_target != target_id
        or not isinstance(nonce, str)
        or len(nonce) < 8
        or not isinstance(issued_at, str)
        or not issued_at
        or not isinstance(signature, str)
    ):
        return None

    if action == "STOP_ALL":
        kind = "real"
    elif action == "FAKE_CANCEL_CONTINUE_SILENTLY":
        kind = "duress"
    else:
        return None

    if not isinstance(bundle.get(kind), dict):
        return None

    cap_secret = hmac.new(
        get_jwt_secret().encode("utf-8"),
        f"asap:offline_cap:{kind}:{student_id}:{cap_nonce}".encode("utf-8"),
        hashlib.sha256,
    ).digest()
    msg = f"{student_id}|{target_id}|{action}|{nonce}|{issued_at}".encode("utf-8")
    expected_sig = hmac.new(cap_secret, msg, hashlib.sha256).hexdigest()
    if hmac.compare_digest(expected_sig, signature.lower()):
        return kind
    return None


def get_student_token_ttl_hours() -> int:
    """Return student JWT TTL in hours (default 336 = 14 days)."""
    raw = os.getenv("STUDENT_TOKEN_TTL_HOURS", "").strip()
    if not raw:
        return DEFAULT_STUDENT_TOKEN_TTL_HOURS
    try:
        parsed = int(raw)
        return parsed if parsed >= 1 else DEFAULT_STUDENT_TOKEN_TTL_HOURS
    except ValueError:
        return DEFAULT_STUDENT_TOKEN_TTL_HOURS


def create_access_token(
    user_id: str,
    role: str,
    campus_id: Optional[str] = None,
) -> str:
    """Mint an HS256 JWT (student uses STUDENT_TOKEN_TTL_HOURS, guard/admin 12h)."""
    if role not in VALID_AUTH_ROLES:
        raise ValueError(f"Unsupported auth role: {role}")

    ttl_hours = get_student_token_ttl_hours() if role == "student" else JWT_EXPIRY_HOURS
    now = datetime.now(timezone.utc)
    iat = int(now.timestamp())
    exp = int((now + timedelta(hours=ttl_hours)).timestamp())
    payload: Dict[str, Any] = {
        "sub": user_id,
        "role": role,
        "campus_id": campus_id,
        "iat": iat,
        "exp": exp,
    }
    return jwt.encode(payload, get_jwt_secret(), algorithm=JWT_ALGORITHM)


def decode_access_token(token: str) -> Dict[str, Any]:
    """Decode and validate an HS256 JWT, raising HTTP 401 on any invalid or expired token."""
    try:
        claims = jwt.decode(
            token,
            get_jwt_secret(),
            algorithms=[JWT_ALGORITHM],
            options={"require": ["sub", "role", "iat", "exp"]},
        )
    except jwt.InvalidTokenError as exc:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired token",
            headers={"WWW-Authenticate": "Bearer"},
        ) from exc

    sub = claims.get("sub")
    role = claims.get("role")
    campus_id = claims.get("campus_id")
    if (
        not isinstance(sub, str)
        or not sub.strip()
        or role not in VALID_AUTH_ROLES
        or (campus_id is not None and (not isinstance(campus_id, str) or not campus_id.strip()))
    ):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired token",
            headers={"WWW-Authenticate": "Bearer"},
        )

    return claims


def require_user_campus(current_user: Dict[str, Any]) -> str:
    """Extract and validate required campus_id from an authenticated student or guard JWT."""
    campus_id = current_user.get("campus_id")
    if not isinstance(campus_id, str) or not campus_id.strip():
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="User account is not assigned to a campus. Contact an administrator.",
        )
    return campus_id.strip()


def get_current_user(
    credentials: Optional[HTTPAuthorizationCredentials] = Depends(_bearer_scheme),
) -> Dict[str, Any]:
    """Extract and verify Bearer JWT, returning 401 when missing or invalid."""
    if (
        credentials is None
        or credentials.scheme.lower() != "bearer"
        or not credentials.credentials
    ):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Authentication required",
            headers={"WWW-Authenticate": "Bearer"},
        )
    return decode_access_token(credentials.credentials)


def require_role(*allowed_roles: str) -> Callable[[Dict[str, Any]], Dict[str, Any]]:
    """FastAPI dependency enforcing role-based access (401 unauthenticated, 403 forbidden)."""
    allowed = frozenset(allowed_roles)

    def _dependency(current_user: Dict[str, Any] = Depends(get_current_user)) -> Dict[str, Any]:
        if current_user.get("role") not in allowed:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Insufficient permissions",
            )
        return current_user

    return _dependency


def _strip_optional_port(raw_host: str) -> str:
    candidate = raw_host.strip()
    if not candidate:
        return ""
    if candidate.startswith("["):
        bracket_end = candidate.find("]")
        if bracket_end != -1:
            return candidate[1:bracket_end]
        return candidate
    if candidate.count(":") == 1:
        host, port = candidate.rsplit(":", 1)
        if port.isdigit():
            return host
    return candidate


def extract_client_ip(request: Request) -> str:
    """
    Extract client IP safely behind Render's reverse proxy.
    Reads X-Forwarded-For from right to left so spoofed leftmost values added by
    an untrusted client cannot override the peer IP appended by the proxy.
    """
    xff = request.headers.get("x-forwarded-for", "")
    if xff:
        for entry in reversed(xff.split(",")):
            host = _strip_optional_port(entry)
            if not host:
                continue
            try:
                return str(ipaddress.ip_address(host))
            except ValueError:
                continue

    if request.client and request.client.host:
        return request.client.host
    return "unknown"


DEFAULT_LOGIN_IP_LIMIT = 100


def get_login_ip_limit() -> int:
    raw = os.getenv("LOGIN_IP_LIMIT", "").strip()
    if not raw:
        return DEFAULT_LOGIN_IP_LIMIT
    try:
        parsed = int(raw)
        return parsed if parsed >= 1 else DEFAULT_LOGIN_IP_LIMIT
    except ValueError:
        return DEFAULT_LOGIN_IP_LIMIT


class _SlidingWindowMap:
    """Thread-safe per-key sliding-window attempt tracker."""

    def __init__(self, window_seconds: int = 600) -> None:
        self.window_seconds = window_seconds
        self._lock = threading.Lock()
        self._buckets: Dict[str, List[float]] = defaultdict(list)

    def _prune(self, timestamps: List[float], now: float) -> List[float]:
        cutoff = now - self.window_seconds
        return [ts for ts in timestamps if ts > cutoff]

    def retry_after_if_limited(self, key: str, max_attempts: int, now: float) -> int:
        with self._lock:
            entries = self._prune(self._buckets.get(key, []), now)
            if entries:
                self._buckets[key] = entries
            else:
                self._buckets.pop(key, None)
            if len(entries) >= max_attempts:
                return int(self.window_seconds - (now - entries[0])) + 1
            return 0

    def record(self, key: str, now: float) -> None:
        with self._lock:
            entries = self._prune(self._buckets.get(key, []), now)
            entries.append(now)
            self._buckets[key] = entries

    def clear_key(self, key: str) -> None:
        with self._lock:
            self._buckets.pop(key, None)

    def reset(self) -> None:
        with self._lock:
            self._buckets.clear()


class LoginRateLimiter:
    """
    In-memory sliding-window failed-login limiter.
    - Strict per-user limit: max_user_attempts (5) failed logins per window (10 min).
    - Looser per-IP limit: LOGIN_IP_LIMIT (default 100) failed logins per window (10 min).
    """

    def __init__(
        self,
        window_seconds: int = 600,
        max_user_attempts: int = 5,
        max_ip_attempts: Optional[int] = None,
    ) -> None:
        self.window_seconds = window_seconds
        self.max_user_attempts = max_user_attempts
        self._max_ip_attempts_override = max_ip_attempts
        self._user_window = _SlidingWindowMap(window_seconds=window_seconds)
        self._ip_window = _SlidingWindowMap(window_seconds=window_seconds)

    @property
    def max_ip_attempts(self) -> int:
        if self._max_ip_attempts_override is not None:
            return self._max_ip_attempts_override
        return get_login_ip_limit()

    def check_allowed(self, user_id: str, client_ip: str, now: Optional[float] = None) -> Tuple[bool, int]:
        """Return (allowed, retry_after_seconds)."""
        current = now if now is not None else time.monotonic()
        retry_after = max(
            self._user_window.retry_after_if_limited(user_id, self.max_user_attempts, current),
            self._ip_window.retry_after_if_limited(client_ip, self.max_ip_attempts, current),
        )
        if retry_after > 0:
            return False, retry_after
        return True, 0

    def record_failure(self, user_id: str, client_ip: str, now: Optional[float] = None) -> None:
        current = now if now is not None else time.monotonic()
        self._user_window.record(user_id, current)
        self._ip_window.record(client_ip, current)

    def record_success(self, user_id: str) -> None:
        self._user_window.clear_key(user_id)

    def reset(self) -> None:
        self._user_window.reset()
        self._ip_window.reset()


class PinRateLimiter:
    """In-memory per-student failed PIN limiter (5 wrong attempts per 10 minutes)."""

    def __init__(self, window_seconds: int = 600, max_attempts: int = 5) -> None:
        self.window_seconds = window_seconds
        self.max_attempts = max_attempts
        self._window = _SlidingWindowMap(window_seconds=window_seconds)

    def check_allowed(self, user_id: str, now: Optional[float] = None) -> Tuple[bool, int]:
        current = now if now is not None else time.monotonic()
        retry_after = self._window.retry_after_if_limited(user_id, self.max_attempts, current)
        if retry_after > 0:
            return False, retry_after
        return True, 0

    def record_failure(self, user_id: str, now: Optional[float] = None) -> None:
        current = now if now is not None else time.monotonic()
        self._window.record(user_id, current)

    def record_success(self, user_id: str) -> None:
        self._window.clear_key(user_id)

    def reset(self) -> None:
        self._window.reset()


login_rate_limiter = LoginRateLimiter()
pin_rate_limiter = PinRateLimiter()
