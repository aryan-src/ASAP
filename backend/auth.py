import ipaddress
import os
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
