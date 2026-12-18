"""Music library file ops under station music_dir (from GET /config)."""

from __future__ import annotations

import io
import os
import zipfile
from pathlib import Path, PurePosixPath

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

_JUNK_NAME_PARTS = frozenset({"__macosx", ".ds_store", "thumbs.db"})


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


def _is_junk_member(rel: str) -> bool:
    parts = PurePosixPath(rel).parts
    return any(p.lower() in _JUNK_NAME_PARTS for p in parts)


def _normalize_zip_member(name: str) -> str | None:
    """Return a safe relative posix path for a zip member, or None to skip."""
    # Zip uses forward slashes; reject Windows drive / absolute / backslash tricks.
    raw = name.replace("\\", "/")
    if not raw or raw.endswith("/"):
        return None
    posix = PurePosixPath(raw)
    if posix.is_absolute() or any(p in ("", ".", "..") for p in posix.parts):
        raise HTTPException(status_code=400, detail=f"invalid zip path: {name}")
    rel = posix.as_posix().lstrip("/")
    if _is_junk_member(rel):
        return None
    if Path(rel).suffix.lower() not in AUDIO_EXTENSIONS:
        return None
    return rel


def _track_dict(root: Path, dest: Path) -> dict:
    st = dest.stat()
    rel = dest.relative_to(root).as_posix()
    return {
        "path": rel,
        "name": dest.name,
        "size": st.st_size,
        "mtime": int(st.st_mtime),
    }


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
    return _track_dict(root, dest)


async def save_relative_upload(root: Path, file: UploadFile, relative_path: str) -> dict:
    dest = _safe_rel(root, relative_path)
    if not _is_audio(dest):
        raise HTTPException(status_code=400, detail="unsupported audio extension")
    if dest.exists():
        raise HTTPException(
            status_code=409,
            detail=f"already exists: {dest.relative_to(root).as_posix()}",
        )
    data = await file.read()
    if not data:
        raise HTTPException(status_code=400, detail="empty file")
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(data)
    return _track_dict(root, dest)


async def save_zip_upload(root: Path, file: UploadFile) -> dict:
    name = Path(file.filename or "").name
    if not name or Path(name).suffix.lower() != ".zip":
        raise HTTPException(status_code=400, detail="expected a .zip file")
    data = await file.read()
    if not data:
        raise HTTPException(status_code=400, detail="empty file")
    try:
        zf = zipfile.ZipFile(io.BytesIO(data))
    except zipfile.BadZipFile as exc:
        raise HTTPException(status_code=400, detail="invalid zip file") from exc

    with zf:
        planned: list[tuple[str, zipfile.ZipInfo]] = []
        for info in zf.infolist():
            if info.is_dir():
                continue
            rel = _normalize_zip_member(info.filename)
            if rel is None:
                continue
            _safe_rel(root, rel)
            planned.append((rel, info))

        if not planned:
            raise HTTPException(status_code=400, detail="zip contains no audio files")

        for rel, _info in planned:
            if (root / rel).exists():
                raise HTTPException(status_code=409, detail=f"already exists: {rel}")

        tracks: list[dict] = []
        for rel, info in planned:
            dest = root / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            with zf.open(info) as src:
                payload = src.read()
            if not payload:
                raise HTTPException(status_code=400, detail=f"empty zip member: {rel}")
            dest.write_bytes(payload)
            tracks.append(_track_dict(root, dest))

    tracks.sort(key=lambda t: t["path"].lower())
    return {"tracks": tracks, "count": len(tracks)}


def delete_track(root: Path, rel: str) -> None:
    target = _safe_rel(root, rel)
    if not target.is_file():
        raise HTTPException(status_code=404, detail="file not found")
    if not _is_audio(target):
        raise HTTPException(status_code=400, detail="not an audio file")
    target.unlink()
