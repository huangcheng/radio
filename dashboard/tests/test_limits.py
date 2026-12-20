"""Pre-parse request body limits (pure ASGI, no server needed)."""

import json

import pytest

from app.limits import BodyLimitMiddleware


class EchoApp:
    """Minimal ASGI app: records calls, drains the body, replies 200."""

    def __init__(self):
        self.called = False
        self.drained = False

    async def __call__(self, scope, receive, send):
        self.called = True
        while True:
            msg = await receive()
            if not msg.get("more_body", False):
                break
        self.drained = True
        await send({"type": "http.response.start", "status": 200, "headers": []})
        await send({"type": "http.response.body", "body": b"ok"})


def _scope(method: str, path: str, content_length: int | None) -> dict:
    headers = []
    if content_length is not None:
        headers.append((b"content-length", str(content_length).encode()))
    return {"type": "http", "method": method, "path": path, "headers": headers}


async def _drive(app, scope, chunks: list[bytes]):
    sent = []
    queue = list(chunks)

    async def receive():
        if queue:
            body = queue.pop(0)
            return {"type": "http.request", "body": body, "more_body": bool(queue)}
        return {"type": "http.request", "body": b"", "more_body": False}

    async def send(msg):
        sent.append(msg)

    await app(scope, receive, send)
    return sent


def _status(sent) -> int:
    return next(m["status"] for m in sent if m["type"] == "http.response.start")


def _body(sent) -> bytes:
    return b"".join(
        m.get("body", b"") for m in sent if m["type"] == "http.response.body"
    )


async def test_json_route_content_length_over_limit_rejected():
    inner = EchoApp()
    app = BodyLimitMiddleware(inner)
    sent = await _drive(app, _scope("POST", "/api/auth/login", 70_000), [b"x"])
    assert _status(sent) == 413
    assert json.loads(_body(sent)) == {"detail": "request body too large"}
    assert not inner.called


async def test_upload_route_allows_large_declared_body():
    inner = EchoApp()
    app = BodyLimitMiddleware(inner)
    sent = await _drive(
        app, _scope("POST", "/api/library", 1_000), [b"x" * 1000]
    )
    assert _status(sent) == 200
    assert inner.called


async def test_upload_route_over_upload_max_rejected():
    inner = EchoApp()
    app = BodyLimitMiddleware(inner)
    sent = await _drive(
        app, _scope("POST", "/api/library", 700_000_000), [b"x"]
    )
    assert _status(sent) == 413
    assert not inner.called


async def test_chunked_stream_over_limit_rejected_midstream():
    inner = EchoApp()
    app = BodyLimitMiddleware(inner)
    chunks = [b"x" * 8192 for _ in range(9)]  # 73728 bytes, no content-length
    sent = await _drive(app, _scope("POST", "/api/auth/login", None), chunks)
    assert _status(sent) == 413
    # The app may start reading, but the stream must abort before it can
    # drain (and spool) the whole body, and it must not answer 200.
    assert inner.drained is False


async def test_get_passes_through_regardless_of_length():
    inner = EchoApp()
    app = BodyLimitMiddleware(inner)
    sent = await _drive(app, _scope("GET", "/api/library", 999_999_999), [])
    assert _status(sent) == 200
    assert inner.called