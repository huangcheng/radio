"""Radio dashboard FastAPI entrypoint."""

from __future__ import annotations

import logging
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any

from fastapi import FastAPI, File, Form, HTTPException, Request, Response, UploadFile
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from prometheus_client import CONTENT_TYPE_LATEST, Counter, generate_latest
from pydantic import BaseModel, Field

from . import auth, database, library, playlists
from . import station as station_client
from .config import settings
from .limits import BodyLimitMiddleware

logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s %(message)s")
logger = logging.getLogger("radio.dashboard")

REQUESTS = Counter("radio_dashboard_requests_total", "Dashboard HTTP requests", ["route"])

SPA_DIST = Path(__file__).resolve().parent.parent / "spa" / "dist"


@asynccontextmanager
async def lifespan(_app: FastAPI):
    await database.connect()
    await auth.bootstrap_admin()
    _setup_otel()
    yield
    await database.close()


app = FastAPI(title="Radio Dashboard", version="0.1.0", lifespan=lifespan)
# Reject oversized bodies before FastAPI parses (and spools) them pre-auth.
app.add_middleware(BodyLimitMiddleware)


class LoginBody(BaseModel):
    username: str = Field(min_length=1, max_length=64)
    password: str = Field(min_length=1, max_length=256)


class PlaylistBody(BaseModel):
    name: str = Field(min_length=1, max_length=120)
    tracks: list[str] | None = None


class ActivatePlaylistBody(BaseModel):
    playlist: str = Field(min_length=1, max_length=64)


def _setup_otel() -> None:
    import os

    if not os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT"):
        return
    try:
        from opentelemetry import trace
        from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
        from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
        from opentelemetry.instrumentation.httpx import HTTPXClientInstrumentor
        from opentelemetry.sdk.resources import Resource
        from opentelemetry.sdk.trace import TracerProvider
        from opentelemetry.sdk.trace.export import BatchSpanProcessor

        resource = Resource.create({"service.name": "radio-dashboard"})
        provider = TracerProvider(resource=resource)
        provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
        trace.set_tracer_provider(provider)
        FastAPIInstrumentor.instrument_app(app)
        HTTPXClientInstrumentor().instrument()
        logger.info("OpenTelemetry enabled")
    except Exception:
        logger.warning("OpenTelemetry setup failed", exc_info=True)


@app.get("/healthz")
async def healthz() -> dict[str, Any]:
    REQUESTS.labels(route="healthz").inc()
    station_up = await station_client.probe_stream()
    return {
        "ok": True,
        "station": "up" if station_up else "down",
        "station_url": settings.station_url,
    }


@app.get("/status")
async def status() -> Any:
    """Public station status: on-air title only, no file, playlist, or queue."""
    REQUESTS.labels(route="status").inc()
    try:
        full = await station_client.get_json("/status")
    except station_client.StationError as exc:
        raise HTTPException(status_code=exc.status_code, detail=str(exc)) from exc
    if not isinstance(full, dict):
        raise HTTPException(status_code=502, detail="invalid station status")
    return station_client.redact_status(full)


@app.get("/api/status/full")
async def full_status(_user: auth.RequireUser) -> Any:
    """Authenticated full station status including playlist / now_playing."""
    REQUESTS.labels(route="status_full").inc()
    try:
        return await station_client.get_json("/status")
    except station_client.StationError as exc:
        raise HTTPException(status_code=exc.status_code, detail=str(exc)) from exc


@app.get("/config")
async def public_config() -> dict[str, Any]:
    """Public-safe station config (no music_dir)."""
    REQUESTS.labels(route="config").inc()
    try:
        full = await station_client.get_json("/config")
    except station_client.StationError as exc:
        raise HTTPException(status_code=exc.status_code, detail=str(exc)) from exc
    if not isinstance(full, dict):
        raise HTTPException(status_code=502, detail="invalid station config")
    return station_client.redact_config(full)


@app.get("/api/config/full")
async def full_config(_user: auth.RequireUser) -> Any:
    """Authenticated full station config including music_dir."""
    REQUESTS.labels(route="config_full").inc()
    try:
        return await station_client.get_json("/config")
    except station_client.StationError as exc:
        raise HTTPException(status_code=exc.status_code, detail=str(exc)) from exc


@app.post("/api/control/skip")
async def skip_track(_user: auth.RequireUser) -> Any:
    """Skip the current track on the private station."""
    REQUESTS.labels(route="control_skip").inc()
    try:
        return await station_client.post_json("/skip")
    except station_client.StationError as exc:
        raise HTTPException(status_code=exc.status_code, detail=str(exc)) from exc


@app.get("/api/playlists")
async def playlists_list(_user: auth.RequireUser) -> Any:
    REQUESTS.labels(route="playlists_list").inc()
    root = await library.music_root()
    return playlists.list_playlists(root)


@app.put("/api/playlists/{slug}")
async def playlists_upsert(
    slug: str,
    body: PlaylistBody,
    _user: auth.RequireUser,
) -> Any:
    REQUESTS.labels(route="playlists_upsert").inc()
    root = await library.music_root()
    catalog = await library.catalog_tracks(root)
    return playlists.upsert_playlist(root, slug, body.name, body.tracks, catalog)


@app.delete("/api/playlists/{slug}")
async def playlists_delete(slug: str, _user: auth.RequireUser) -> Any:
    REQUESTS.labels(route="playlists_delete").inc()
    root = await library.music_root()
    result = playlists.delete_playlist(root, slug)
    # Tell the station which playlist is now active; surface failures so
    # the operator knows the broadcast may still use the old selection.
    try:
        await station_client.post_json(
            f"/playlist/activate?playlist={result['active']}"
        )
    except station_client.StationError as exc:
        raise HTTPException(status_code=exc.status_code, detail=str(exc)) from exc
    return result


@app.post("/api/playlists/activate")
async def playlists_activate(body: ActivatePlaylistBody, _user: auth.RequireUser) -> Any:
    REQUESTS.labels(route="playlists_activate").inc()
    root = await library.music_root()
    # Validate the slug exists without persisting, switch the station
    # first, and write the durable active flag only when it agreed.
    doc = playlists.load_doc(root)
    if body.playlist not in doc["playlists"]:
        raise HTTPException(status_code=404, detail="playlist not found")
    try:
        await station_client.post_json(f"/playlist/activate?playlist={body.playlist}")
    except station_client.StationError as exc:
        raise HTTPException(status_code=exc.status_code, detail=str(exc)) from exc
    return playlists.set_active_local(root, body.playlist)


@app.get("/metrics")
async def metrics() -> Response:
    REQUESTS.labels(route="metrics").inc()
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/api/auth/status")
async def auth_status() -> dict[str, Any]:
    count = await database.fetchval("SELECT COUNT(*) FROM users")
    return {"configured": bool(count and count > 0)}


@app.post("/api/auth/login")
async def login(body: LoginBody, response: Response, request: Request) -> dict[str, str]:
    ip = request.client.host if request.client else "?"
    auth.check_login_rate(body.username, ip)
    row = await auth.get_user_by_username(body.username)
    if row is None:
        # Constant-work verify: unknown usernames must not answer faster.
        auth.verify_password(auth.dummy_hash(), body.password)
        auth.note_login_failure(body.username, ip)
        raise HTTPException(status_code=401, detail="invalid username or password")
    if not auth.verify_password(row["password_hash"], body.password):
        auth.note_login_failure(body.username, ip)
        raise HTTPException(status_code=401, detail="invalid username or password")
    auth.reset_login_rate(body.username, ip)
    token = auth.mint_token(row["username"], row["id"], row["token_version"])
    auth.set_session_cookie(response, token)
    return {"token": token, "username": row["username"]}


@app.post("/api/auth/logout")
async def logout(response: Response, user: auth.RequireUser) -> dict[str, bool]:
    # Revoke server-side: clearing the cookie alone leaves the bearer token
    # valid, and an unauthenticated logout is a cross-site nuisance vector.
    await auth.revoke_sessions(user["id"])
    auth.clear_session_cookie(response)
    return {"ok": True}


@app.get("/api/auth/me")
async def me(user: auth.RequireUser) -> dict[str, Any]:
    return {"id": user["id"], "username": user["username"]}


@app.get("/api/library")
async def library_list(_user: auth.RequireUser) -> dict[str, Any]:
    """List local music_dir tracks plus any WebDAV catalog from the station."""
    REQUESTS.labels(route="library_list").inc()
    root = await library.music_root()
    tracks = await library.catalog_tracks(root)
    return {"music_dir": str(root), "tracks": tracks, "count": len(tracks)}


@app.post("/api/library")
async def library_upload(
    _user: auth.RequireUser,
    file: UploadFile = File(...),
    relative_path: str | None = Form(None),
) -> dict[str, Any]:
    """Upload audio, a .zip album, or a nested path (folder upload via relative_path)."""
    REQUESTS.labels(route="library_upload").inc()
    root = await library.music_root()
    name = Path(file.filename or "").name
    if Path(name).suffix.lower() == ".zip":
        return await library.save_zip_upload(root, file)
    if relative_path and relative_path.strip():
        return await library.save_relative_upload(root, file, relative_path)
    return await library.save_upload(root, file)


@app.delete("/api/library")
async def library_delete(
    _user: auth.RequireUser,
    path: str,
) -> dict[str, bool]:
    """Delete a track by relative path under music_dir (?path=...)."""
    REQUESTS.labels(route="library_delete").inc()
    root = await library.music_root()
    library.delete_track(root, path)
    return {"ok": True}


def _spa_index() -> FileResponse:
    index = SPA_DIST / "index.html"
    if not index.is_file():
        raise HTTPException(status_code=503, detail="SPA not built")
    return FileResponse(index)


if SPA_DIST.is_dir():
    assets = SPA_DIST / "assets"
    if assets.is_dir():
        app.mount("/assets", StaticFiles(directory=assets), name="assets")

    @app.get("/")
    async def spa_root():
        return _spa_index()

    @app.get("/login")
    async def spa_login():
        return _spa_index()

    @app.get("/dashboard")
    @app.get("/dashboard/library")
    @app.get("/dashboard/playlists")
    async def spa_dashboard():
        return _spa_index()

    @app.get("/{full_path:path}")
    async def spa_fallback(full_path: str):
        # Do not steal API-ish paths that missed a router.
        if full_path.startswith(("api/", "assets/")):
            raise HTTPException(status_code=404, detail="not found")
        candidate = SPA_DIST / full_path
        if candidate.is_file() and SPA_DIST in candidate.resolve().parents:
            return FileResponse(candidate)
        return _spa_index()
else:

    @app.get("/")
    async def spa_missing():
        return JSONResponse(
            {"detail": "SPA not built; run npm run build in dashboard/spa"},
            status_code=503,
        )
