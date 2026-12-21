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


def _zip_audio_members(zf: zipfile.ZipFile) -> list[tuple[str, zipfile.ZipInfo]]:
    planned: list[tuple[str, zipfile.ZipInfo]] = []
    for info in zf.infolist():
        if info.is_dir():
            continue
        rel = _normalize_zip_member(info.filename)
        if rel is None:
            continue
        planned.append((rel, info))
    return planned


def _track_dict(root: Path, dest: Path) -> dict:
    st = dest.stat()
    rel = dest.relative_to(root).as_posix()
    return {
        "path": rel,
        "name": dest.name,
        "size": st.st_size,
        "mtime": int(st.st_mtime),
        "source": "file",
    }


def _zip_member_track(zip_rel: str, member: str, size: int, mtime: int) -> dict:
    path = f"{zip_rel}/{member}"
    return {
        "path": path,
        "name": Path(member).name,
        "size": size,
        "mtime": mtime,
        "source": "zip",
        "zip": zip_rel,
    }


def is_webdav_path(rel: str) -> bool:
    rel = rel.strip().lstrip("/")
    return rel == "webdav" or rel.startswith("webdav/")


async def catalog_tracks(root: Path) -> list[dict]:
    """Prefer the station catalog (all storage backends). Fall back to a local walk."""
    try:
        payload = await station_client.get_json("/library")
    except station_client.StationError:
        return list_tracks(root)
    if isinstance(payload, dict) and isinstance(payload.get("tracks"), list):
        return [_normalize_catalog_track(t) for t in payload["tracks"] if isinstance(t, dict)]
    return list_tracks(root)


def _normalize_catalog_track(track: dict) -> dict:
    out = {
        "path": str(track.get("path") or ""),
        "name": str(track.get("name") or Path(str(track.get("path") or "")).name),
        "size": int(track.get("size") or 0),
        "mtime": int(track.get("mtime") or 0),
        "source": str(track.get("source") or "file"),
    }
    if track.get("zip"):
        out["zip"] = str(track["zip"])
    return out


def list_tracks(root: Path) -> list[dict]:
    items: list[dict] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d != ".cache"]
        base = Path(dirpath)
        for name in filenames:
            path = base / name
            if path.suffix.lower() == ".zip":
                zip_rel = path.relative_to(root).as_posix()
                try:
                    st = path.stat()
                    mtime = int(st.st_mtime)
                except OSError:
                    mtime = 0
                try:
                    with zipfile.ZipFile(path) as zf:
                        for member, info in _zip_audio_members(zf):
                            items.append(
                                _zip_member_track(zip_rel, member, info.file_size, mtime)
                            )
                except zipfile.BadZipFile:
                    continue
                continue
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
                    "source": "file",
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
    """Store the .zip as-is under music_dir (station expands members on scan)."""
    name = Path(file.filename or "").name
    if not name or Path(name).suffix.lower() != ".zip":
        raise HTTPException(status_code=400, detail="expected a .zip file")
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
    try:
        zf = zipfile.ZipFile(io.BytesIO(data))
    except zipfile.BadZipFile as exc:
        raise HTTPException(status_code=400, detail="invalid zip file") from exc

    with zf:
        planned = _zip_audio_members(zf)
        if not planned:
            raise HTTPException(status_code=400, detail="zip contains no audio files")
        for rel, _info in planned:
            if ".." in PurePosixPath(rel).parts:
                raise HTTPException(status_code=400, detail=f"invalid zip path: {rel}")

    dest.write_bytes(data)
    st = dest.stat()
    mtime = int(st.st_mtime)
    zip_rel = name
    tracks = [
        _zip_member_track(zip_rel, member, info.file_size, mtime) for member, info in planned
    ]
    tracks.sort(key=lambda t: t["path"].lower())
    return {"tracks": tracks, "count": len(tracks), "zip": zip_rel}


def _zip_archive_for_rel(root: Path, rel: str) -> Path | None:
    """If rel is a .zip or a virtual member path under a .zip, return the archive path."""
    parts = PurePosixPath(rel.strip().lstrip("/")).parts
    if not parts:
        return None
    for i, part in enumerate(parts):
        if part.lower().endswith(".zip"):
            zip_rel = "/".join(parts[: i + 1])
            target = _safe_rel(root, zip_rel)
            if target.is_file() and target.suffix.lower() == ".zip":
                return target
            return None
    return None


def delete_track(root: Path, rel: str) -> None:
    if is_webdav_path(rel):
        raise HTTPException(status_code=400, detail="WebDAV tracks are read-only")
    archive = _zip_archive_for_rel(root, rel)
    if archive is not None:
        archive.unlink()
        return
    target = _safe_rel(root, rel)
    if not target.is_file():
        raise HTTPException(status_code=404, detail="file not found")
    if not _is_audio(target):
        raise HTTPException(status_code=400, detail="not an audio file")
    target.unlink()
