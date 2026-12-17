"""Username/password auth with Postgres users and JWT cookies."""

from __future__ import annotations

import logging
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
    """Create the first operator from env when the users table is empty."""
    if not settings.admin_user or not settings.admin_password:
        return
    count = await database.fetchval("SELECT COUNT(*) FROM users")
    if count and count > 0:
        return
    await database.execute(
        "INSERT INTO users (username, password_hash) VALUES ($1, $2)",
        settings.admin_user,
        hash_password(settings.admin_password),
    )
    logger.info("bootstrapped admin user %r", settings.admin_user)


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
