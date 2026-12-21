"""Smoke tests that do not require Postgres or a live station."""

import io
import zipfile
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import AsyncMock, patch

import pytest
from fastapi import HTTPException, UploadFile

from app.library import (
    _safe_rel,
    delete_track,
    list_tracks,
    save_relative_upload,
    save_zip_upload,
)
from app.main import skip_track
from app import playlists as playlists_mod
from app.station import redact_config, redact_status


def _upload(filename: str, data: bytes) -> UploadFile:
    return UploadFile(file=io.BytesIO(data), filename=filename)


def _make_zip(members: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        for name, payload in members.items():
            zf.writestr(name, payload)
    return buf.getvalue()


def test_redact_config_drops_music_dir():
    full = {
        "music_dir": "/var/lib/radio/music",
        "formats": ["mp3", "aac"],
        "default_format": "mp3",
        "bitrate_kbps": 192,
        "scan_interval_ms": 5000,
        "stream_url": "http://localhost/stream",
        "station_name": "Radio",
    }
    public = redact_config(full)
    assert "music_dir" not in public
    assert "scan_interval_ms" not in public
    assert public["station_name"] == "Radio"
    assert public["formats"] == ["mp3", "aac"]
    assert public["bitrate_kbps"] == 192


@pytest.mark.asyncio
async def test_skip_track_proxies_station_post():
    with patch("app.main.station_client.post_json", new_callable=AsyncMock) as mock_post:
        mock_post.return_value = {"ok": True}
        result = await skip_track(_user={"id": 1, "username": "admin"})
    assert result == {"ok": True}
    mock_post.assert_awaited_once_with("/skip")


def test_playlists_crud_and_refs(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    (root / "a.flac").write_bytes(b"a")
    (root / "b.flac").write_bytes(b"b")
    data = _make_zip({"Album/01.flac": b"z"})
    (root / "album.zip").write_bytes(data)

    listed = playlists_mod.list_playlists(root)
    assert listed["active"] == "all"
    assert any(p["slug"] == "all" for p in listed["playlists"])

    out = playlists_mod.upsert_playlist(
        root, "chill", "Chill", ["b.flac", "a.flac", "album.zip/Album/01.flac"]
    )
    chill = next(p for p in out["playlists"] if p["slug"] == "chill")
    assert chill["tracks"] == ["b.flac", "a.flac", "album.zip/Album/01.flac"]
    assert chill["track_count"] == 3

    with pytest.raises(HTTPException) as unknown:
        playlists_mod.upsert_playlist(root, "bad", "Bad", ["missing.flac"])
    assert unknown.value.status_code == 400

    playlists_mod.set_active_local(root, "chill")
    assert playlists_mod.load_doc(root)["active"] == "chill"

    playlists_mod.delete_playlist(root, "chill")
    doc = playlists_mod.load_doc(root)
    assert "chill" not in doc["playlists"]
    assert doc["active"] == "all"

    ref = playlists_mod.library_path_to_ref(root, "album.zip/Album/01.flac")
    assert ref.startswith("zip:")
    assert ref.endswith("!Album/01.flac")
    assert playlists_mod.ref_to_library_path(root, ref) == "album.zip/Album/01.flac"


def test_redact_status_drops_music_metadata():
    full = {
        "station": "Radio",
        "stream_url": "http://localhost/stream",
        "now_playing": {"file": "a.flac", "title": "Secret Track"},
        "current_index": 3,
        "playlist": [{"file": "a.flac", "title": "Secret Track"}],
        "queue": [{"file": "b.flac", "title": "Next"}],
        "listeners": {"mp3": 2},
    }
    public = redact_status(full)
    assert public == {
        "station": "Radio",
        "stream_url": "http://localhost/stream",
        "listeners": {"mp3": 2},
        "now_playing": {"title": "Secret Track"},
    }
    assert "file" not in public["now_playing"]
    assert "playlist" not in public
    assert "queue" not in public
    assert "current_index" not in public


def test_redact_status_idle_and_blank_title():
    idle = redact_status(
        {
            "station": "Radio",
            "stream_url": "http://localhost/stream",
            "now_playing": None,
            "listeners": {},
        }
    )
    assert idle["now_playing"] is None

    blank = redact_status(
        {
            "station": "Radio",
            "stream_url": "http://localhost/stream",
            "now_playing": {"file": "a.flac", "title": "  "},
            "listeners": {},
        }
    )
    assert blank["now_playing"] is None
    assert "file" not in blank


def test_safe_rel_blocks_traversal(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    (root / "a.flac").write_bytes(b"x")
    assert _safe_rel(root, "a.flac").name == "a.flac"
    with pytest.raises(HTTPException):
        _safe_rel(root, "../etc/passwd")


def test_list_tracks_filters_audio(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    (root / "song.flac").write_bytes(b"audio")
    (root / "notes.txt").write_text("nope")
    tracks = list_tracks(root)
    assert [t["path"] for t in tracks] == ["song.flac"]


async def test_zip_stored_intact_lists_audio_members(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    data = _make_zip(
        {
            "Album Name/01.flac": b"track-one",
            "Album Name/cover.jpg": b"not-audio",
            "__MACOSX/._01.flac": b"junk",
            "Album Name/notes.txt": b"liner",
        }
    )
    result = await save_zip_upload(root, _upload("album.zip", data))
    assert result["count"] == 1
    assert result["zip"] == "album.zip"
    assert result["tracks"][0]["path"] == "album.zip/Album Name/01.flac"
    assert result["tracks"][0]["source"] == "zip"
    assert (root / "album.zip").is_file()
    assert (root / "album.zip").read_bytes() == data
    assert not (root / "Album Name").exists()
    listed = list_tracks(root)
    assert [t["path"] for t in listed] == ["album.zip/Album Name/01.flac"]
    assert listed[0]["source"] == "zip"


async def test_zip_slip_rejected(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    data = _make_zip({"../escape.flac": b"evil"})
    with pytest.raises(HTTPException) as exc:
        await save_zip_upload(root, _upload("evil.zip", data))
    assert exc.value.status_code == 400
    assert not (root / "evil.zip").exists()
    assert not (tmp_path / "escape.flac").exists()


async def test_zip_conflict_returns_409(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    (root / "album.zip").write_bytes(b"existing-zip")
    data = _make_zip({"Album/a.flac": b"new"})
    with pytest.raises(HTTPException) as exc:
        await save_zip_upload(root, _upload("album.zip", data))
    assert exc.value.status_code == 409
    assert "album.zip" in str(exc.value.detail)


async def test_delete_zip_member_removes_archive(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    data = _make_zip({"Album/a.flac": b"a", "Album/b.flac": b"b"})
    await save_zip_upload(root, _upload("album.zip", data))
    delete_track(root, "album.zip/Album/a.flac")
    assert not (root / "album.zip").exists()
    assert list_tracks(root) == []


async def test_relative_upload_creates_nested(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    track = await save_relative_upload(
        root,
        _upload("01.flac", b"nested-audio"),
        "My Album/01.flac",
    )
    assert track["path"] == "My Album/01.flac"
    assert (root / "My Album" / "01.flac").read_bytes() == b"nested-audio"


async def test_relative_upload_traversal_rejected(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    with pytest.raises(HTTPException) as exc:
        await save_relative_upload(
            root,
            _upload("x.flac", b"x"),
            "../outside.flac",
        )
    assert exc.value.status_code == 400


def test_playlists_mutate_reloads_under_lock(tmp_path: Path, monkeypatch):
    """A write committed between lock acquisition and the reload must be
    observed by the mutation fn (reload happens inside the lock)."""
    root = tmp_path / "music"
    root.mkdir()
    playlists_mod.list_playlists(root)  # create the file

    real_lock = playlists_mod._locked

    @contextmanager
    def lock_then_concurrent_write(r):
        with real_lock(r):
            # Simulate a writer that committed just before we took the lock.
            other = playlists_mod.load_doc(r)
            other["playlists"]["other"] = {"name": "Other", "tracks": []}
            playlists_mod.save_doc(r, other)
            yield

    monkeypatch.setattr(playlists_mod, "_locked", lock_then_concurrent_write)
    seen = {}

    def observe(doc):
        seen.update(doc["playlists"])
        doc["playlists"]["mine"] = {"name": "Mine", "tracks": []}
        return doc

    playlists_mod.mutate_doc(root, observe)
    assert "other" in seen, "mutate_doc did not reload inside the lock"
    final = playlists_mod.load_doc(root)
    assert "other" in final["playlists"] and "mine" in final["playlists"]


def test_save_doc_leaves_no_tmp_files(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    playlists_mod.list_playlists(root)
    leftovers = [p.name for p in root.iterdir() if ".tmp" in p.name]
    assert leftovers == []


async def test_activate_station_first_no_persist_on_failure(monkeypatch, tmp_path: Path):
    from app import main as main_mod
    from app.station import StationError

    root = tmp_path / "music"
    root.mkdir()
    (root / "a.flac").write_bytes(b"a")
    playlists_mod.upsert_playlist(root, "chill", "Chill", ["a.flac"])

    async def fake_root():
        return root

    monkeypatch.setattr(main_mod.library, "music_root", fake_root)
    called = {"local": False}

    def fake_local(root, slug):
        called["local"] = True
        return {}

    monkeypatch.setattr(main_mod.playlists, "set_active_local", fake_local)

    async def failing_post(path):
        raise StationError("station returned 503")

    monkeypatch.setattr(main_mod.station_client, "post_json", failing_post)
    body = main_mod.ActivatePlaylistBody(playlist="chill")
    with pytest.raises(HTTPException) as exc:
        await main_mod.playlists_activate(body, _user={"id": 1, "username": "admin"})
    assert exc.value.status_code == 502
    assert not called["local"], "persisted active flag despite station failure"


async def test_delete_propagation_failure_surfaces(monkeypatch, tmp_path: Path):
    from app import main as main_mod
    from app.station import StationError

    root = tmp_path / "music"
    root.mkdir()
    (root / "a.flac").write_bytes(b"a")
    playlists_mod.upsert_playlist(root, "chill", "Chill", ["a.flac"])

    async def fake_root():
        return root

    monkeypatch.setattr(main_mod.library, "music_root", fake_root)

    async def failing_post(path):
        raise StationError("station unreachable")

    monkeypatch.setattr(main_mod.station_client, "post_json", failing_post)
    with pytest.raises(HTTPException) as exc:
        await main_mod.playlists_delete("chill", _user={"id": 1, "username": "admin"})
    assert exc.value.status_code == 502


def test_webdav_playlist_refs(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    catalog = [
        {"path": "webdav/Album/01.flac", "name": "01.flac", "size": 1, "mtime": 0, "source": "webdav"},
        {
            "path": "webdav/pack.zip/Album/02.flac",
            "name": "02.flac",
            "size": 1,
            "mtime": 0,
            "source": "webdav-zip",
            "zip": "webdav/pack.zip",
        },
    ]
    assert playlists_mod.library_path_to_ref(root, "webdav/Album/01.flac") == "dav:Album/01.flac"
    assert (
        playlists_mod.library_path_to_ref(root, "webdav/pack.zip/Album/02.flac")
        == "zip:dav:pack.zip!Album/02.flac"
    )
    assert playlists_mod.ref_to_library_path(root, "dav:Album/01.flac") == "webdav/Album/01.flac"
    assert (
        playlists_mod.ref_to_library_path(root, "zip:dav:pack.zip!Album/02.flac")
        == "webdav/pack.zip/Album/02.flac"
    )
    out = playlists_mod.upsert_playlist(
        root,
        "remote",
        "Remote",
        ["webdav/Album/01.flac", "webdav/pack.zip/Album/02.flac"],
        catalog,
    )
    remote = next(p for p in out["playlists"] if p["slug"] == "remote")
    assert remote["tracks"] == ["webdav/Album/01.flac", "webdav/pack.zip/Album/02.flac"]
    with pytest.raises(HTTPException) as missing:
        playlists_mod.upsert_playlist(root, "bad", "Bad", ["webdav/missing.flac"], catalog)
    assert missing.value.status_code == 400


def test_webdav_delete_rejected(tmp_path: Path):
    from app.library import delete_track

    root = tmp_path / "music"
    root.mkdir()
    with pytest.raises(HTTPException) as exc:
        delete_track(root, "webdav/Album/01.flac")
    assert exc.value.status_code == 400


def test_playlist_refs_are_root_relative(tmp_path: Path):
    """Refs must not embed host-specific absolute paths: the station joins
    them onto its own music_dir (symlinked paths like /tmp vs /private/tmp
    must not break resolution)."""
    root = tmp_path / "music"
    root.mkdir()
    (root / "a.flac").write_bytes(b"a")
    (root / "album.zip").write_bytes(_make_zip({"Album/01.flac": b"z"}))

    ref = playlists_mod.library_path_to_ref(root, "a.flac")
    assert ref == "a.flac", f"expected root-relative ref, got {ref}"
    zref = playlists_mod.library_path_to_ref(root, "album.zip/Album/01.flac")
    assert zref == "zip:album.zip!Album/01.flac", f"got {zref}"
    assert playlists_mod.ref_to_library_path(root, ref) == "a.flac"
    assert playlists_mod.ref_to_library_path(root, zref) == "album.zip/Album/01.flac"
    # Legacy absolute refs still display and validate.
    abs_ref = str((root / "a.flac").resolve())
    assert playlists_mod.ref_to_library_path(root, abs_ref) == "a.flac"
    refs = playlists_mod.validate_track_paths(root, [abs_ref, "a.flac"])
    assert refs == ["a.flac"]


def test_load_doc_missing_file_does_not_write(tmp_path: Path):
    """Reads must not create the file outside the lock (race family)."""
    root = tmp_path / "music"
    root.mkdir()
    doc = playlists_mod.load_doc(root)
    assert doc["active"] == "all"
    assert not (root / ".playlists.json").exists(), "load_doc wrote on read"
