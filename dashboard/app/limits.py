"""Reject oversized request bodies before any parsing happens.

FastAPI reads the full body (and spools multipart files to disk) before
auth dependencies run, so the cap must live in front of the app.
"""

from __future__ import annotations

import json

_BODY_METHODS = frozenset({"POST", "PUT", "PATCH"})


class BodyLimitMiddleware:
    """Pure ASGI middleware capping request body bytes per route class."""

    def __init__(
        self,
        app,
        default_max: int = 65_536,
        upload_max: int = 629_145_600,
        upload_paths: tuple[str, ...] = ("/api/library",),
    ):
        self.app = app
        self.default_max = default_max
        self.upload_max = upload_max
        self.upload_paths = upload_paths

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http" or scope["method"] not in _BODY_METHODS:
            await self.app(scope, receive, send)
            return
        path = scope.get("path", "")
        limit = (
            self.upload_max
            if any(path == p or path.startswith(p + "/") for p in self.upload_paths)
            else self.default_max
        )
        for name, value in scope.get("headers", []):
            if name == b"content-length":
                try:
                    declared = int(value)
                except ValueError:
                    await self._reject(send)
                    return
                if declared > limit:
                    await self._reject(send)
                    return
                break

        seen = 0

        async def guarded_receive():
            nonlocal seen
            message = await receive()
            if message["type"] == "http.request":
                seen += len(message.get("body", b""))
                if seen > limit:
                    raise _BodyTooLarge()
            return message

        try:
            await self.app(scope, guarded_receive, send)
        except _BodyTooLarge:
            await self._reject(send)

    async def _reject(self, send) -> None:
        body = json.dumps({"detail": "request body too large"}).encode()
        await send(
            {
                "type": "http.response.start",
                "status": 413,
                "headers": [
                    (b"content-type", b"application/json"),
                    (b"content-length", str(len(body)).encode()),
                ],
            }
        )
        await send({"type": "http.response.body", "body": body})


class _BodyTooLarge(Exception):
    pass