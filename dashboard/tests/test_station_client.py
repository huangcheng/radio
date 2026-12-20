"""Station client sends the control token header when configured."""

from unittest.mock import AsyncMock, MagicMock, patch

import httpx

from app import station as station_client


async def test_post_json_sends_control_header_when_set():
    response = MagicMock(spec=httpx.Response)
    response.status_code = 200
    response.content = b'{"ok": true}'
    response.json.return_value = {"ok": True}
    client = AsyncMock()
    client.request.return_value = response
    ctx = AsyncMock()
    ctx.__aenter__.return_value = client
    with (
        patch("app.station.httpx.AsyncClient", return_value=ctx),
        patch("app.station.settings") as mock_settings,
    ):
        mock_settings.station_url = "http://127.0.0.1:8000"
        mock_settings.station_timeout_sec = 3.0
        mock_settings.control_token = "tok-123"
        result = await station_client.post_json("/skip")
        assert result == {"ok": True}
        kwargs = client.request.await_args.kwargs
        assert kwargs["headers"] == {"X-Radio-Control": "tok-123"}


async def test_post_json_no_header_when_token_empty():
    response = MagicMock(spec=httpx.Response)
    response.status_code = 200
    response.content = b'{"ok": true}'
    response.json.return_value = {"ok": True}
    client = AsyncMock()
    client.request.return_value = response
    ctx = AsyncMock()
    ctx.__aenter__.return_value = client
    with (
        patch("app.station.httpx.AsyncClient", return_value=ctx),
        patch("app.station.settings") as mock_settings,
    ):
        mock_settings.station_url = "http://127.0.0.1:8000"
        mock_settings.station_timeout_sec = 3.0
        mock_settings.control_token = ""
        await station_client.post_json("/skip")
        assert client.request.await_args.kwargs["headers"] == {}