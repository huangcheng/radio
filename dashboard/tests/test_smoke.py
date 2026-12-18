"""Smoke tests that do not require Postgres or a live station."""

import io
import zipfile
from pathlib import Path

import pytest
from fastapi import HTTPException, UploadFile

from app.library import (
    _safe_rel,
    list_tracks,
    save_relative_upload,
    save_zip_upload,
)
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
    }
    assert "now_playing" not in public
    assert "playlist" not in public
    assert "queue" not in public
    assert "current_index" not in public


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


async def test_zip_extracts_nested_audio_skips_non_audio(tmp_path: Path):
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
    assert result["tracks"][0]["path"] == "Album Name/01.flac"
    assert (root / "Album Name" / "01.flac").read_bytes() == b"track-one"
    assert not (root / "Album Name" / "cover.jpg").exists()
    assert not (root / "__MACOSX").exists()


async def test_zip_slip_rejected(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    data = _make_zip({"../escape.flac": b"evil"})
    with pytest.raises(HTTPException) as exc:
        await save_zip_upload(root, _upload("evil.zip", data))
    assert exc.value.status_code == 400
    assert not (tmp_path / "escape.flac").exists()


async def test_zip_conflict_returns_409(tmp_path: Path):
    root = tmp_path / "music"
    root.mkdir()
    album = root / "Album"
    album.mkdir()
    (album / "a.flac").write_bytes(b"existing")
    data = _make_zip({"Album/a.flac": b"new", "Album/b.flac": b"other"})
    with pytest.raises(HTTPException) as exc:
        await save_zip_upload(root, _upload("album.zip", data))
    assert exc.value.status_code == 409
    assert "Album/a.flac" in str(exc.value.detail)
    assert not (album / "b.flac").exists()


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
