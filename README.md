# radio

An Erlang/OTP internet radio station. One playlist feeds live MP3, AAC, FLAC and WAV streams on a single DNAS-compatible HTTP/ICY endpoint.

The listen protocol is HTTP/ICY. Ultravox, YP directory publishing and HLS are outside the project's scope.

## Quick start

Install Erlang/OTP 26+, `rebar3` and `ffmpeg` (including `libmp3lame` for MP3). Keep the audio library outside the project.

```bash
export RADIO_MUSIC_DIR=/absolute/path/to/your/library
rebar3 shell
```

Open `http://127.0.0.1:8000/stream` in a player such as VLC. An empty library leaves listeners connected until the first playable file arrives.

To inspect the response without opening an endless audio stream:

```bash
curl -sSI -H 'Icy-MetaData: 1' 'http://127.0.0.1:8000/stream?format=aac'
```

## Stream URL

| URL | Format |
|-----|--------|
| `/stream` or `/` | Configured default (initially **MP3**) |
| `/stream?format=mp3` | MP3 |
| `/stream?format=aac` | AAC (ADTS) |
| `/stream?format=flac` | FLAC of the station PCM |
| `/stream?format=wav` | Uncompressed WAV PCM |

Legacy aliases still work: `/stream.mp3`, `/stream.aac`, `/stream.flac`, `/stream.wav`. `GET` listens; `HEAD` returns headers without subscribing. Unknown or disabled formats return **400**, unknown paths **404**, and other methods **405**. `format=ape` returns **501** because FFmpeg cannot encode APE.

Send `Icy-MetaData: 1` to receive UTF-8 `StreamTitle` updates. Each interval starts with audio, then a metadata length byte and the indicated number of 16-byte blocks. A zero length means the title has not changed. Without that request header the response body is just audio.

## Configuration

Set station options in [`config/sys.config`](config/sys.config) before starting the application.

| Key | Meaning |
|-----|---------|
| `music_dir` | Library directory, default `/var/lib/radio/music`. `RADIO_MUSIC_DIR` overrides it. |
| `scan_interval_ms` | Rescan interval in milliseconds (default `5000`, positive). |
| `listen_host` / `listen_port` | Bind address, default `127.0.0.1:8000`. `RADIO_LISTEN_PORT` overrides the port. |
| `public_scheme` / `public_host` / `public_port` | Public URL and `icy-url`. Defaults to HTTP, `localhost` and the listening port. |
| `default_format` | Default for `/stream` (`mp3`). If disabled, the first enabled format wins. |
| `formats` | Nonempty list of live outputs, default `[mp3, aac, flac, wav]`. |
| `bitrate_kbps` | MP3/AAC target, default `192`, clamped to 32–320. |
| `icy_metaint` | Audio bytes per metadata interval (default `16000`, positive). |
| `station_name` | Fallback `icy-name` when no track is playing. Otherwise the current filename without its extension is shown. |

Enable fewer outputs to reduce CPU use, e.g. `{formats, [mp3, aac]}`. Use port `0` for an OS-assigned test port.

## Playback

The library is scanned recursively in sorted path order. New files append to the queue; removed files drop out of the upcoming queue without interrupting the current track. When the queue drains, the full library plays again. Unreadable tracks are skipped, with a retry delay after a failed pass.

FFmpeg decodes each track once to **44.1 kHz, stereo, 16-bit PCM**. That sample clock feeds WAV directly and one continuous encoder per enabled compressed format. FLAC is lossless relative to the station PCM, not necessarily the original file. Each listener receives its own WAV or FLAC header, including when joining mid-track.

In the Erlang shell:

```erlang
radio_playlist:now_playing().
radio_playlist:queue().
radio_playlist:skip().
radio_library:size().
radio_hub:listener_count(mp3).
radio_listener:port().
radio_config:stream_url().
radio_config:stream_url(flac).
```

## Gateway and releases

For a public station, replace `radio.example.com` in the [Caddy 2 site](deploy/Caddyfile) or the [nginx `http {}` snippet](deploy/nginx.conf). Both forward to `127.0.0.1:8000` without response buffering or compression. Caddy manages HTTPS; configure TLS separately for nginx. Set `public_scheme`, `public_host` and `public_port` to the external address.

**Start with a fresh installation for this revision.** Its process state and supervision differ from earlier builds. `./scripts/build-release.sh` produces `_build/releases/radio-0.1.0.tar.gz`. Extract it into an empty directory outside `_build` and retain the original archive. See [local releases and compatible patch upgrades](deploy/UPGRADES.md) for installation, upgrade and dev reload commands.

## Verification

```bash
rebar3 eunit
rebar3 xref
python3 scripts/test-gateways.py
./scripts/test-release.sh
```

EUnit uses temporary audio, loopback sockets and FFmpeg to verify mid-track joins and decode both sides of a track change. The gateway test uses Python 3.8+ and skips missing proxy binaries. The release test builds and upgrades a disposable installation. None needs a running station or your music library.
