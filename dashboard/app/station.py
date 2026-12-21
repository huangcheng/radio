"""HTTP client for the private station API."""

from __future__ import annotations

import logging
from typing import Any

import httpx

from .config import settings

logger = logging.getLogger("radio.dashboard.station")

PUBLIC_CONFIG_KEYS = (
    "station_name",
    "formats",
    "default_format",
    "bitrate_kbps",
    "stream_url",
)

# Public listen surface may show the on-air title. File paths, playlist,
# and queue stay on the authenticated status route.
PUBLIC_STATUS_KEYS = (
    "station",
    "stream_url",
    "listeners",
)


class StationError(Exception):
    def __init__(self, message: str, status_code: int = 502):
        super().__init__(message)
        self.status_code = status_code


async def get_json(path: str) -> Any:
    return await _request_json("GET", path)


async def post_json(path: str) -> Any:
    return await _request_json("POST", path)


async def _request_json(method: str, path: str) -> Any:
    url = settings.station_url.rstrip("/") + path
    headers = {}
    if settings.control_token:
        headers["X-Radio-Control"] = settings.control_token
    try:
        async with httpx.AsyncClient(timeout=settings.station_timeout_sec) as client:
            response = await client.request(method, url, headers=headers)
    except httpx.HTTPError as exc:
        logger.warning("station %s %s failed: %s", method, path, exc)
        raise StationError("station unreachable") from exc
    if response.status_code >= 400:
        raise StationError(f"station returned {response.status_code}", status_code=502)
    if not response.content:
        return {"ok": True}
    return response.json()


async def probe_stream() -> bool:
    url = settings.station_url.rstrip("/") + "/stream"
    try:
        async with httpx.AsyncClient(timeout=settings.station_timeout_sec) as client:
            response = await client.head(url)
        return response.status_code < 500
    except httpx.HTTPError:
        return False


def redact_config(full: dict[str, Any]) -> dict[str, Any]:
    return {key: full[key] for key in PUBLIC_CONFIG_KEYS if key in full}


def public_now_playing(raw: Any) -> dict[str, str] | None:
    """Return the on-air title only. Drop file names and any other fields."""
    if not isinstance(raw, dict):
        return None
    title = raw.get("title")
    if not isinstance(title, str):
        return None
    title = title.strip()
    if not title:
        return None
    return {"title": title}


def redact_status(full: dict[str, Any]) -> dict[str, Any]:
    out = {key: full[key] for key in PUBLIC_STATUS_KEYS if key in full}
    if "listeners" not in out:
        out["listeners"] = {}
    out["now_playing"] = public_now_playing(full.get("now_playing"))
    return out
