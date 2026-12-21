"""Named playlists stored as `{music_dir}/.playlists.json`.

The dashboard is the only durable writer. Mutations take an exclusive
file lock and reload the document inside it, so concurrent requests and
external edits cannot be clobbered by a stale load-then-write.
"""

from __future__ import annotations

import fcntl
import json
import os
import re
import tempfile
from contextlib import contextmanager
from pathlib import Path, PurePosixPath
from typing import Any, Callable

from fastapi import HTTPException

from .library import _safe_rel, _zip_archive_for_rel, is_webdav_path, list_tracks

PLAYLISTS_FILE = ".playlists.json"
LOCK_FILE = ".playlists.lock"
_SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")


def playlists_path(root: Path) -> Path:
    return root / PLAYLISTS_FILE


def _default_doc() -> dict[str, Any]:
    return {
        "active": "all",
        "playlists": {
            "all": {"name": "All tracks", "tracks": None},
        },
    }


def load_doc(root: Path) -> dict[str, Any]:
    """Read-only: a missing file yields the default doc without writing.

    Creating the file on read raced concurrent writers outside the lock;
    mutate_doc creates it under the lock when a mutation needs it.
    """
    path = playlists_path(root)
    if not path.is_file():
        return _default_doc()
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise HTTPException(status_code=500, detail=f"invalid playlists file: {exc}") from exc
    if not isinstance(raw, dict):
        raise HTTPException(status_code=500, detail="invalid playlists file")
    playlists = raw.get("playlists")
    if not isinstance(playlists, dict):
        playlists = {}
    if "all" not in playlists:
        playlists["all"] = {"name": "All tracks", "tracks": None}
    active = raw.get("active") or "all"
    if active not in playlists:
        active = "all"
    return {"active": active, "playlists": playlists}


def save_doc(root: Path, doc: dict[str, Any]) -> None:
    path = playlists_path(root)
    payload = json.dumps(doc, ensure_ascii=False, indent=2) + "\n"
    # Unique tmp name: a fixed name races with any other writer.
    fd, tmp_name = tempfile.mkstemp(dir=root, prefix=".playlists-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(payload)
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


@contextmanager
def _locked(root: Path):
    lock_path = root / LOCK_FILE
    with open(lock_path, "a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)


def mutate_doc(root: Path, fn: Callable[[dict[str, Any]], dict[str, Any]]) -> dict[str, Any]:
    """Apply fn to a freshly loaded doc under an exclusive lock, then save."""
    with _locked(root):
        doc = load_doc(root)
        updated = fn(doc)
        save_doc(root, updated)
        return updated


def validate_slug(slug: str, *, allow_all: bool = True) -> str:
    slug = (slug or "").strip()
    if not _SLUG_RE.match(slug):
        raise HTTPException(
            status_code=400,
            detail="slug must be lowercase alphanumeric (plus _-) and start with a letter or digit",
        )
    if slug == "all" and not allow_all:
        raise HTTPException(status_code=400, detail="cannot modify the built-in 'all' playlist that way")
    return slug


def library_path_to_ref(root: Path, rel: str) -> str:
    """Convert dashboard library path to a station track ref.

    Refs are root-relative (plain path or zip:<zip-rel>!<member>): the
    station joins them onto its own music_dir. Absolute host paths would
    break when the two processes see different path forms (symlinks).
    """
    rel = rel.strip().lstrip("/")
    if is_webdav_path(rel):
        return _webdav_path_to_ref(rel)
    archive = _zip_archive_for_rel(root, rel)
    if archive is not None:
        zip_rel = archive.relative_to(root).as_posix()
        if rel == zip_rel:
            raise HTTPException(status_code=400, detail="expected a zip member path, not the zip itself")
        prefix = zip_rel + "/"
        if not rel.startswith(prefix):
            raise HTTPException(status_code=400, detail=f"invalid zip member path: {rel}")
        member = rel[len(prefix) :]
        if not member or ".." in Path(member).parts:
            raise HTTPException(status_code=400, detail=f"invalid zip member path: {rel}")
        return f"zip:{zip_rel}!{member}"
    dest = _safe_rel(root, rel)
    if not dest.is_file():
        raise HTTPException(status_code=400, detail=f"unknown track: {rel}")
    return dest.relative_to(root).as_posix()


def ref_to_library_path(root: Path, ref: str) -> str | None:
    """Best-effort reverse of library_path_to_ref for API display.

    Accepts root-relative refs and legacy absolute refs.
    """
    root_res = root.resolve()
    if ref.startswith("dav:"):
        rest = ref[4:].strip().lstrip("/")
        if not rest or ".." in Path(rest).parts:
            return None
        return f"webdav/{rest}"
    if ref.startswith("zip:dav:"):
        rest = ref[8:]
        if "!" not in rest:
            return None
        zip_rel, member = rest.split("!", 1)
        zip_rel = zip_rel.strip().lstrip("/")
        member = member.strip().lstrip("/")
        if not zip_rel or not member or ".." in Path(zip_rel).parts or ".." in Path(member).parts:
            return None
        return f"webdav/{zip_rel}/{member}"
    if ref.startswith("zip:"):
        rest = ref[4:]
        if "!" not in rest:
            return None
        zip_path_s, member = rest.split("!", 1)
        try:
            zip_path = Path(zip_path_s)
            if not zip_path.is_absolute():
                zip_path = root / zip_path
            rel_zip = zip_path.resolve().relative_to(root_res).as_posix()
        except (ValueError, OSError):
            return None
        return f"{rel_zip}/{member}"
    try:
        path = Path(ref)
        if not path.is_absolute():
            path = root / path
        return path.resolve().relative_to(root_res).as_posix()
    except (ValueError, OSError):
        return None


def known_library_paths(root: Path, catalog: list[dict] | None = None) -> set[str]:
    tracks = catalog if catalog is not None else list_tracks(root)
    return {t["path"] for t in tracks}


def validate_track_paths(
    root: Path, paths: list[str], catalog: list[dict] | None = None
) -> list[str]:
    known = known_library_paths(root, catalog)
    refs: list[str] = []
    seen: set[str] = set()
    for raw in paths:
        if not isinstance(raw, str) or not raw.strip():
            raise HTTPException(status_code=400, detail="empty track path")
        display = ref_to_library_path(root, raw.strip())
        if display is None or display not in known:
            raise HTTPException(status_code=400, detail=f"unknown track: {raw}")
        ref = library_path_to_ref(root, display)
        if ref in seen:
            continue
        seen.add(ref)
        refs.append(ref)
    return refs


def _webdav_path_to_ref(rel: str) -> str:
    rest = rel.strip().lstrip("/")
    if rest == "webdav":
        raise HTTPException(status_code=400, detail="invalid webdav path")
    if rest.startswith("webdav/"):
        rest = rest[len("webdav/") :]
    if not rest or ".." in Path(rest).parts:
        raise HTTPException(status_code=400, detail="invalid webdav path")
    parts = PurePosixPath(rest).parts
    for i, part in enumerate(parts):
        if part.lower().endswith(".zip"):
            zip_rel = "/".join(parts[: i + 1])
            if rest == zip_rel:
                raise HTTPException(
                    status_code=400, detail="expected a zip member path, not the zip itself"
                )
            if i < len(parts) - 1:
                member = "/".join(parts[i + 1 :])
                return f"zip:dav:{zip_rel}!{member}"
    return f"dav:{rest}"


def list_playlists(root: Path) -> dict[str, Any]:
    doc = load_doc(root)
    active = doc["active"]
    items = []
    for slug, defn in sorted(doc["playlists"].items(), key=lambda kv: kv[0]):
        tracks = defn.get("tracks")
        display_tracks: list[str] | None
        if tracks is None:
            display_tracks = None
            count = None
        else:
            display_tracks = []
            for ref in tracks:
                if not isinstance(ref, str):
                    continue
                display = ref_to_library_path(root, ref) or ref
                display_tracks.append(display)
            count = len(display_tracks)
        items.append(
            {
                "slug": slug,
                "name": defn.get("name") or slug,
                "tracks": display_tracks,
                "track_count": count,
                "active": slug == active,
            }
        )
    return {"active": active, "playlists": items}


def upsert_playlist(
    root: Path,
    slug: str,
    name: str,
    tracks: list[str] | None,
    catalog: list[dict] | None = None,
) -> dict[str, Any]:
    slug = validate_slug(slug)
    if slug == "all":
        if tracks is not None:
            raise HTTPException(status_code=400, detail="'all' playlist always uses the full library")

        def apply(doc: dict[str, Any]) -> dict[str, Any]:
            doc["playlists"]["all"] = {"name": name.strip() or "All tracks", "tracks": None}
            return doc

        mutate_doc(root, apply)
        return list_playlists(root)
    if tracks is None:
        raise HTTPException(status_code=400, detail="named playlists require a tracks array")
    refs = validate_track_paths(root, tracks, catalog)

    def apply(doc: dict[str, Any]) -> dict[str, Any]:
        doc["playlists"][slug] = {"name": name.strip() or slug, "tracks": refs}
        return doc

    mutate_doc(root, apply)
    return list_playlists(root)


def delete_playlist(root: Path, slug: str) -> dict[str, Any]:
    slug = validate_slug(slug, allow_all=True)
    if slug == "all":
        raise HTTPException(status_code=400, detail="cannot delete the built-in 'all' playlist")

    def apply(doc: dict[str, Any]) -> dict[str, Any]:
        if slug not in doc["playlists"]:
            raise HTTPException(status_code=404, detail="playlist not found")
        del doc["playlists"][slug]
        if doc["active"] == slug:
            doc["active"] = "all"
        return doc

    mutate_doc(root, apply)
    return list_playlists(root)


def set_active_local(root: Path, slug: str) -> dict[str, Any]:
    slug = validate_slug(slug)

    def apply(doc: dict[str, Any]) -> dict[str, Any]:
        if slug not in doc["playlists"]:
            raise HTTPException(status_code=404, detail="playlist not found")
        doc["active"] = slug
        return doc

    mutate_doc(root, apply)
    return list_playlists(root)
