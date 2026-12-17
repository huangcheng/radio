"""Smoke tests that do not require Postgres or a live station."""

from pathlib import Path

import pytest
from fastapi import HTTPException

from app.library import _safe_rel, list_tracks
from app.station import redact_config, redact_status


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
