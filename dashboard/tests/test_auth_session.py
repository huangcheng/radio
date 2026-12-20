"""DB-backed session revocation, login throttle, logout hardening."""

import time
from unittest.mock import AsyncMock, patch

import pytest
from fastapi import HTTPException, Request, Response

from app import auth
from app.main import LoginBody, login, logout


def _request_with_cookie(token: str) -> Request:
    scope = {
        "type": "http",
        "method": "POST",
        "path": "/",
        "headers": [(b"cookie", f"radio_session={token}".encode())],
        "client": ("127.0.0.1", 1234),
        "query_string": b"",
    }
    return Request(scope)


async def test_current_user_rejects_stale_token_version():
    token = auth.mint_token("admin", 1, 0)
    with patch("app.database.fetchrow", new_callable=AsyncMock) as fetchrow:
        fetchrow.return_value = {"id": 1, "username": "admin", "token_version": 1}
        with pytest.raises(HTTPException) as exc:
            await auth.current_user(_request_with_cookie(token))
        assert exc.value.status_code == 401


async def test_current_user_rejects_deleted_user():
    token = auth.mint_token("admin", 1, 0)
    with patch("app.database.fetchrow", new_callable=AsyncMock) as fetchrow:
        fetchrow.return_value = None
        with pytest.raises(HTTPException) as exc:
            await auth.current_user(_request_with_cookie(token))
        assert exc.value.status_code == 401


async def test_current_user_accepts_matching_row():
    token = auth.mint_token("admin", 1, 2)
    with patch("app.database.fetchrow", new_callable=AsyncMock) as fetchrow:
        fetchrow.return_value = {"id": 1, "username": "admin", "token_version": 2}
        user = await auth.current_user(_request_with_cookie(token))
        assert user == {"id": 1, "username": "admin", "token_version": 2}


async def test_current_user_rejects_garbage_token():
    with pytest.raises(HTTPException) as exc:
        await auth.current_user(_request_with_cookie("not-a-jwt"))
    assert exc.value.status_code == 401


async def test_current_user_db_outage_is_503_never_allow():
    token = auth.mint_token("admin", 1, 0)
    with patch("app.database.fetchrow", new_callable=AsyncMock) as fetchrow:
        fetchrow.side_effect = OSError("db down")
        with pytest.raises(HTTPException) as exc:
            await auth.current_user(_request_with_cookie(token))
        assert exc.value.status_code == 503


def test_login_rate_limit_per_username_and_ip():
    auth.reset_login_rate("u", "ip")
    for _ in range(5):
        auth.note_login_failure("u", "ip")
    with pytest.raises(HTTPException) as exc:
        auth.check_login_rate("u", "ip")
    assert exc.value.status_code == 429
    # Other usernames on the same IP are unaffected.
    auth.check_login_rate("other", "ip")
    auth.reset_login_rate("u", "ip")
    auth.check_login_rate("u", "ip")


async def test_login_unknown_user_still_verifies_dummy_hash():
    body = LoginBody(username="ghost", password="x")
    response = Response()
    with (
        patch("app.auth.get_user_by_username", new_callable=AsyncMock) as get_user,
        patch("app.auth.verify_password", wraps=auth.verify_password) as verify,
    ):
        get_user.return_value = None
        auth.reset_login_rate("ghost", "127.0.0.1")
        with pytest.raises(HTTPException) as exc:
            await login(body, response, _request_with_cookie(""))
        assert exc.value.status_code == 401
        verify.assert_called_once()


async def test_logout_revokes_sessions_and_clears_cookie():
    response = Response()
    user = {"id": 7, "username": "admin", "token_version": 0}
    with patch("app.auth.revoke_sessions", new_callable=AsyncMock) as revoke:
        result = await logout(response, user)
        assert result == {"ok": True}
        revoke.assert_awaited_once_with(7)
    cookie = response.headers.get("set-cookie", "")
    assert "radio_session=" in cookie
    assert "Max-Age=0" in cookie or 'max-age=0' in cookie.lower()


async def test_revoke_sessions_bumps_token_version():
    with patch("app.database.execute", new_callable=AsyncMock) as execute:
        await auth.revoke_sessions(7)
        execute.assert_awaited_once()
        query = execute.await_args.args[0]
        assert "token_version = token_version + 1" in query
        assert execute.await_args.args[1] == 7