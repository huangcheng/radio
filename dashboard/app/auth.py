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

# Well-known bootstrap passwords that must never become real credentials.
PLACEHOLDER_PASSWORDS = frozenset({"change-me", "admin", "password", "changeme"})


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


def mint_token(username: str, user_id: int) -> str:
    now = int(time.time())
    payload = {
        "sub": username,
        "uid": user_id,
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
        "SELECT id, username, password_hash, created_at FROM users WHERE username = $1",
        username,
    )


def current_user(request: Request) -> dict:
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
    return {"id": claims.get("uid"), "username": claims.get("sub")}


RequireUser = Annotated[dict, Depends(current_user)]
