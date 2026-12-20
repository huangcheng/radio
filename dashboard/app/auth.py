"""Username/password auth with Postgres users and JWT cookies."""

from __future__ import annotations

import logging
import secrets
import time
from typing import Annotated

import jwt
from argon2 import PasswordHasher
from argon2.exceptions import VerifyMismatchError
from fastapi import Depends, HTTPException, Request, Response

from . import database
from .config import settings

logger = logging.getLogger("radio.dashboard.auth")
_hasher = PasswordHasher()
# Constant-work verify target for unknown usernames (no timing oracle).
_DUMMY_HASH = _hasher.hash("radio-dummy-password")

# Well-known bootstrap passwords that must never become real credentials.
PLACEHOLDER_PASSWORDS = frozenset({"change-me", "admin", "password", "changeme"})

# Login throttle: per (username, ip), sliding window.
_LOGIN_WINDOW_SEC = 300.0
_LOGIN_MAX_FAILURES = 5
_failures: dict[tuple[str, str], list[float]] = {}


def dummy_hash() -> str:
    return _DUMMY_HASH


def check_login_rate(username: str, ip: str) -> None:
    key = (username, ip)
    now = time.monotonic()
    hits = [t for t in _failures.get(key, []) if now - t < _LOGIN_WINDOW_SEC]
    _failures[key] = hits
    if len(hits) >= _LOGIN_MAX_FAILURES:
        retry = int(_LOGIN_WINDOW_SEC - (now - hits[0])) + 1
        raise HTTPException(
            status_code=429,
            detail="too many failed logins; try again later",
            headers={"Retry-After": str(retry)},
        )


def note_login_failure(username: str, ip: str) -> None:
    _failures.setdefault((username, ip), []).append(time.monotonic())


def reset_login_rate(username: str, ip: str) -> None:
    _failures.pop((username, ip), None)


async def revoke_sessions(user_id: int) -> None:
    """Invalidate every issued token for the user (logout, rotation)."""
    await database.execute(
        "UPDATE users SET token_version = token_version + 1 WHERE id = $1",
        user_id,
    )


def hash_password(password: str) -> str:
    return _hasher.hash(password)


def verify_password(password_hash: str, password: str) -> bool:
    try:
        return _hasher.verify(password_hash, password)
    except VerifyMismatchError:
        return False
    except Exception:
        logger.warning("password hash verify failed", exc_info=True)
        return False


def mint_token(username: str, user_id: int, token_version: int) -> str:
    now = int(time.time())
    payload = {
        "sub": username,
        "uid": user_id,
        "ver": token_version,
        "iat": now,
        "exp": now + settings.jwt_ttl_sec,
    }
    return jwt.encode(payload, settings.session_secret, algorithm="HS256")


def decode_token(token: str) -> dict:
    return jwt.decode(token, settings.session_secret, algorithms=["HS256"])


def set_session_cookie(response: Response, token: str) -> None:
    response.set_cookie(
        key=settings.cookie_name,
        value=token,
        httponly=True,
        secure=settings.cookie_secure,
        samesite="lax",
        max_age=settings.jwt_ttl_sec,
        path="/",
    )


def clear_session_cookie(response: Response) -> None:
    response.delete_cookie(key=settings.cookie_name, path="/")


async def bootstrap_admin() -> None:
    """Create the first operator when the users table is empty.

    Env credentials are used when set to a non-placeholder password;
    otherwise a random password is generated and logged exactly once.
    """
    count = await database.fetchval("SELECT COUNT(*) FROM users")
    if count and count > 0:
        return
    username = settings.admin_user or "admin"
    password = settings.admin_password
    if password and password in PLACEHOLDER_PASSWORDS:
        logger.error(
            "refusing to bootstrap admin with a placeholder password; "
            "set RADIO_ADMIN_PASSWORD to a strong value or leave it empty "
            "to generate one"
        )
        return
    if not password:
        password = secrets.token_urlsafe(18)
        logger.warning(
            "generated initial admin password for %r: %s "
            "(change it after first login)",
            username,
            password,
        )
    await database.execute(
        "INSERT INTO users (username, password_hash) VALUES ($1, $2)",
        username,
        hash_password(password),
    )
    logger.info("bootstrapped admin user %r", username)


async def get_user_by_username(username: str):
    return await database.fetchrow(
        "SELECT id, username, password_hash, token_version, created_at "
        "FROM users WHERE username = $1",
        username,
    )


async def current_user(request: Request) -> dict:
    token = request.cookies.get(settings.cookie_name)
    if not token:
        auth = request.headers.get("authorization") or ""
        if auth.lower().startswith("bearer "):
            token = auth[7:].strip()
    if not token:
        raise HTTPException(status_code=401, detail="not authenticated")
    try:
        claims = decode_token(token)
    except jwt.PyJWTError as exc:
        raise HTTPException(status_code=401, detail="invalid session") from exc
    # Recheck the principal: removed accounts and rotated credentials must
    # not keep working until the token expires.
    try:
        row = await database.fetchrow(
            "SELECT id, username, token_version FROM users WHERE id = $1",
            claims.get("uid"),
        )
    except HTTPException:
        raise
    except Exception as exc:
        logger.warning("session recheck failed", exc_info=True)
        raise HTTPException(
            status_code=503, detail="auth backend unavailable"
        ) from exc
    if (
        row is None
        or row["username"] != claims.get("sub")
        or row["token_version"] != claims.get("ver", 0)
    ):
        raise HTTPException(status_code=401, detail="invalid session")
    return {
        "id": row["id"],
        "username": row["username"],
        "token_version": row["token_version"],
    }


RequireUser = Annotated[dict, Depends(current_user)]
