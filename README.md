# radio

Monorepo for an Erlang/OTP internet radio station and a Python/React dashboard.

- **`station/`** — DNAS-compatible HTTP/ICY streams (MP3, AAC, FLAC, WAV)
- **`dashboard/`** — FastAPI BFF + React listening UI (TanStack Router), Postgres auth

Ultravox, YP directory publishing, and HLS are out of scope. Examples use
`radio.example.com` only — do not commit operator hostnames.

## Layout

```
radio/
  station/       OTP ICY station
  dashboard/     FastAPI + spa/
  docker-compose.yml
```

## Quick start (station)

Install Erlang/OTP 27+, `rebar3`, and `ffmpeg` (with `libmp3lame` for MP3). Keep
the audio library outside the repo.

```bash
cd station
export RADIO_MUSIC_DIR=/absolute/path/to/your/library
rebar3 shell
```

Open `http://127.0.0.1:8000/stream` in a player. Empty libraries leave listeners
connected until the first playable file arrives.

Optional remote library (read, list, broadcast). Credentials stay in the
environment; the URL must not embed userinfo:

```bash
export RADIO_WEBDAV_URL=https://dav.example.com/music
export RADIO_WEBDAV_USER=radio
export RADIO_WEBDAV_PASSWORD=secret
```

Storage backends live behind `radio_store`. Local `music_dir` is always on;
WebDAV is enabled by `RADIO_WEBDAV_URL`. The station lists the remote folder,
downloads the current (and next) track into `RADIO_CACHE_DIR`, and keeps
`.playlists.json` on `music_dir`. Dashboard uploads still write to the local
library; remote tracks are read-only. The same backend interface is the
extension point for later stores such as S3-compatible object storage.

```bash
curl -sSI -H 'Icy-MetaData: 1' 'http://127.0.0.1:8000/stream?format=aac'
curl -sS 'http://127.0.0.1:8000/status'
curl -sS 'http://127.0.0.1:8000/config'
```

## Public vs private paths

With Caddy (see [`station/deploy/Caddyfile`](station/deploy/Caddyfile)):

| Path | Owner |
|------|--------|
| `/stream*` | Station (public audio) |
| `/`, SPA, `/status`, `/healthz`, `/config`, `/api/*` | Dashboard BFF |

Station `:8000/status` and `:8000/config` stay on the private network. The BFF
proxies them; public `/config` omits `music_dir`.

## Stream URL (station)

| URL | Format |
|-----|--------|
| `/stream` or `/` | Configured default (initially **MP3**) |
| `/stream?format=mp3` | MP3 |
| `/stream?format=aac` | AAC (ADTS) |
| `/stream?format=flac` | FLAC of the station PCM |
| `/stream?format=wav` | Uncompressed WAV PCM |
| `/status` | JSON now-playing / playlist / listeners |
| `/config` | JSON station settings (`music_dir`, formats, bitrate, …) |
| `/library` | JSON catalog of local and WebDAV tracks (private) |

Legacy aliases: `/stream.mp3`, `/stream.aac`, `/stream.flac`, `/stream.wav`.

Send `Icy-MetaData: 1` for UTF-8 `StreamTitle` updates.

## Configuration (station)

Edit [`station/config/sys.config`](station/config/sys.config).

| Key | Meaning |
|-----|---------|
| `music_dir` | Library directory; `RADIO_MUSIC_DIR` overrides |
| `webdav_url` | Optional WebDAV library root; `RADIO_WEBDAV_URL` overrides |
| `scan_interval_ms` | Rescan interval (default `5000`) |
| `listen_host` / `listen_port` | Bind; `RADIO_LISTEN_PORT` overrides port |
| `public_scheme` / `public_host` / `public_port` | Public URL / `icy-url` |
| `default_format` / `formats` | Live outputs |
| `bitrate_kbps` | MP3/AAC target (32–320, default `192`) |
| `icy_metaint` | Bytes per metadata interval |
| `station_name` | Display / icy-name fallback |

## Dashboard

See [`dashboard/README.md`](dashboard/README.md). Compose stack:

```bash
docker compose up --build
```

Postgres and the station port stay unpublished; dashboard listens on `8091`.

## Verification

```bash
cd station && rebar3 eunit && rebar3 xref
python3 station/scripts/test-gateways.py
./station/scripts/test-release.sh

cd dashboard && pip install -e ".[dev]" && pytest
cd spa && npm install && npm run build
```

## Releases

Host/tarball OTP releases and hot upgrades: [`station/deploy/UPGRADES.md`](station/deploy/UPGRADES.md).
Docker image replace is a full BEAM restart, not an OTP hot-upgrade path.
