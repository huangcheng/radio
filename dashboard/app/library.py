"""Music library file ops under station music_dir (from GET /config)."""

from __future__ import annotations

import os
from pathlib import Path

from fastapi import HTTPException, UploadFile

from . import station as station_client

AUDIO_EXTENSIONS = frozenset(
    {
        ".mp3",
        ".flac",
        ".wav",
        ".m4a",
        ".aac",
        ".ogg",
        ".opus",
        ".wma",
        ".aiff",
        ".aif",
        ".alac",
        ".mp4",
    }
)


async def music_root() -> Path:
    try:
        cfg = await station_client.get_json("/config")
    except station_client.StationError as exc:
        raise HTTPException(status_code=exc.status_code, detail=str(exc)) from exc
    if not isinstance(cfg, dict) or not cfg.get("music_dir"):
        raise HTTPException(status_code=502, detail="station config missing music_dir")
    root = Path(str(cfg["music_dir"])).resolve()
    if not root.is_dir():
        raise HTTPException(status_code=500, detail=f"music_dir is not a directory: {root}")
    return root


def _safe_rel(root: Path, rel: str) -> Path:
    rel = rel.strip().lstrip("/")
    if not rel or rel in (".", "..") or ".." in Path(rel).parts:
        raise HTTPException(status_code=400, detail="invalid path")
    target = (root / rel).resolve()
    try:
        target.relative_to(root)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail="path escapes music_dir") from exc
    return target


def _is_audio(path: Path) -> bool:
    return path.suffix.lower() in AUDIO_EXTENSIONS


def list_tracks(root: Path) -> list[dict]:
    items: list[dict] = []
    for dirpath, _dirnames, filenames in os.walk(root):
        base = Path(dirpath)
        for name in filenames:
            path = base / name
            if not _is_audio(path):
                continue
            rel = path.relative_to(root).as_posix()
            try:
                st = path.stat()
                size = st.st_size
                mtime = int(st.st_mtime)
            except OSError:
                size = 0
                mtime = 0
            items.append(
                {
                    "path": rel,
                    "name": name,
                    "size": size,
                    "mtime": mtime,
                }
            )
    items.sort(key=lambda x: x["path"].lower())
    return items


async def save_upload(root: Path, file: UploadFile) -> dict:
    name = Path(file.filename or "").name
    if not name or name in (".", ".."):
        raise HTTPException(status_code=400, detail="missing filename")
    if Path(name).suffix.lower() not in AUDIO_EXTENSIONS:
        raise HTTPException(status_code=400, detail="unsupported audio extension")
    dest = (root / name).resolve()
    try:
        dest.relative_to(root)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail="path escapes music_dir") from exc
    if dest.exists():
        raise HTTPException(status_code=409, detail=f"already exists: {name}")
    data = await file.read()
    if not data:
        raise HTTPException(status_code=400, detail="empty file")
    dest.write_bytes(data)
    st = dest.stat()
    return {"path": name, "name": name, "size": st.st_size, "mtime": int(st.st_mtime)}


def delete_track(root: Path, rel: str) -> None:
    target = _safe_rel(root, rel)
    if not target.is_file():
        raise HTTPException(status_code=404, detail="file not found")
    if not _is_audio(target):
        raise HTTPException(status_code=400, detail="not an audio file")
    target.unlink()
