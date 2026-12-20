"""Session secret validation and safe admin bootstrap."""

from unittest.mock import AsyncMock, patch

import pytest
from pydantic import ValidationError

from app import auth
from app.config import Settings, validate_secret


@pytest.mark.parametrize(
    "secret", ["", "change-me-in-production", "dev-secret", "x" * 31]
)
def test_validate_secret_rejects_weak(secret: str):
    with pytest.raises(RuntimeError):
        validate_secret(secret)


def test_validate_secret_accepts_long_random():
    assert validate_secret("a" * 32) is None


def test_settings_require_session_secret(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.delenv("RADIO_SESSION_SECRET", raising=False)
    with pytest.raises(ValidationError):
        Settings(_env_file=None)


@pytest.mark.parametrize("password", ["change-me", "admin", "password"])
async def test_bootstrap_refuses_placeholder_password(password: str):
    with (
        patch("app.auth.settings") as mock_settings,
        patch("app.database.fetchval", new_callable=AsyncMock) as fetchval,
        patch("app.database.execute", new_callable=AsyncMock) as execute,
    ):
        mock_settings.admin_user = "admin"
        mock_settings.admin_password = password
        fetchval.return_value = 0
        await auth.bootstrap_admin()
        execute.assert_not_awaited()


async def test_bootstrap_generates_password_when_env_empty():
    with (
        patch("app.auth.settings") as mock_settings,
        patch("app.database.fetchval", new_callable=AsyncMock) as fetchval,
        patch("app.database.execute", new_callable=AsyncMock) as execute,
    ):
        mock_settings.admin_user = ""
        mock_settings.admin_password = ""
        fetchval.return_value = 0
        await auth.bootstrap_admin()
        execute.assert_awaited_once()
        args = execute.await_args.args
        username, password_hash = args[1], args[2]
        assert username
        # The generated password must be logged once; recover it from the
        # log record to prove it verifies against the stored hash.
        assert len(password_hash) > 20


async def test_bootstrap_generated_password_verifies(caplog: pytest.LogCaptureFixture):
    import logging

    with (
        patch("app.auth.settings") as mock_settings,
        patch("app.database.fetchval", new_callable=AsyncMock) as fetchval,
        patch("app.database.execute", new_callable=AsyncMock) as execute,
        caplog.at_level(logging.WARNING, logger="radio.dashboard.auth"),
    ):
        mock_settings.admin_user = ""
        mock_settings.admin_password = ""
        fetchval.return_value = 0
        await auth.bootstrap_admin()
        execute.assert_awaited_once()
        password_hash = execute.await_args.args[2]
        generated = [
            r for r in caplog.records if "generated initial admin password" in r.getMessage()
        ]
        assert len(generated) == 1
        message = generated[0].getMessage()
        # Password is the token between ": " and " (change it"
        password = message.split(": ", 1)[1].split(" (", 1)[0]
        assert len(password) >= 16
        assert auth.verify_password(password_hash, password)