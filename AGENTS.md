---
description: Project conventions for the radio repo — an Erlang/OTP internet radio station. Overrides the global AGENTS.md where they conflict; everything else there still applies.
alwaysApply: true
---

# radio — project instructions

Erlang/OTP internet radio station. One playlist feeds live MP3, AAC, FLAC and WAV
streams from a single DNAS-compatible HTTP/ICY endpoint. No dependencies beyond
`kernel` and `stdlib`. Out of scope: Ultravox, YP directory publishing, HLS.

This file overrides the global `AGENTS.md` only where it says so. Everything in the
global file (language, communication, git, protecting existing work) still applies.

## Toolchain

- Erlang/OTP **27 or newer**. The code uses `maps:from_keys/2`, `lists:uniq/1` and
  the `json` module, none of which exist on OTP 26.
- `rebar3`, `ffmpeg` and `ffprobe` on `PATH`. MP3 output needs an `ffmpeg` built
  with `libmp3lame`.
- Python 3.8+ for the gateway test. `caddy` and `nginx` are optional; the test
  skips whichever is missing.
- Audio libraries live **outside the repo**. Never add media files; `.gitignore`
  bans every audio extension.

## Commands

All of these pass on a clean checkout and need no running station or music library.

| Command | What it proves | Cost |
|---------|----------------|------|
| `rebar3 compile` | Builds | seconds |
| `rebar3 xref` | No unresolved or undefined calls | seconds |
| `rebar3 eunit` | Config, ICY framing, stream-start alignment, slow-listener eviction, and end-to-end HTTP/streaming with real `ffmpeg` on loopback port 0 | ~5 s |
| `python3 scripts/test-gateways.py` | `deploy/Caddyfile` and `deploy/nginx.conf` forward ICY headers and metadata without buffering or compression | ~1 s |
| `./scripts/test-release.sh` | Builds a release, prepares a patch, applies it live, and verifies after restart — all in a throwaway copy | ~15 s |

Run `rebar3 eunit` and `rebar3 xref` after every change. Run
`./scripts/test-release.sh` before publishing any release or when touching the
`scripts/` or `deploy/` tooling.

To listen locally:

```bash
export RADIO_MUSIC_DIR=/absolute/path/to/your/library
rebar3 shell
```

Then open `http://127.0.0.1:8000/stream` in a player, or inspect headers with
`curl -sSI -H 'Icy-MetaData: 1' 'http://127.0.0.1:8000/stream?format=aac'`.
Shell helpers: `radio_playlist:now_playing/0`, `radio_playlist:queue/0`,
`radio_playlist:skip/0`, `radio_library:size/0`, `radio_hub:listener_count/1`,
`radio_config:stream_url/1`.

For a hot code reload during development, start the shell with
`rebar3 shell --sname radio_dev@localhost` and run `./scripts/reload-dev.sh` from
the same checkout. Restart the shell after adding or removing modules.

## Architecture

Data flows one way: `radio_library` → `radio_playlist` → `radio_decoder` →
`radio_encoder` → `radio_hub` → `radio_listener`. Each module owns one job and
runs as its own process; there is no shared state beyond process messages.

| Module | Owns | Key invariant |
|--------|------|---------------|
| `radio_app` | Validates config, checks `ffmpeg` exists, ensures `music_dir`, starts the supervisor | Refuses to start with invalid config or a missing `ffmpeg` |
| `radio_sup` | `one_for_one` over library, one hub per format, one encoder per non-WAV format, playlist, listener | A crashed format never resets the playlist or other formats |
| `radio_config` | Reads and validates `sys.config`, resolves `/stream?format=` to a format | Every invalid value raises `{invalid_config, Key, Value}` |
| `radio_library` | Polls `music_dir` every `scan_interval_ms`, keeps a sorted track list | Publishes only on change; a stale scan never overwrites a newer one |
| `radio_playlist` | The queue: play head-to-tail, append new files, drop removed ones, wrap when drained | The linked decoder's `'EXIT'` is the single source of track completion |
| `radio_decoder` | One short-lived process per track; runs `ffmpeg -re` to 44.1 kHz stereo 16-bit PCM and clocks it out in 50 ms ticks | **This is the only pacer.** Never pace output by byte count |
| `radio_encoder` | One long-lived `ffmpeg` port per compressed format, fed raw PCM | Retries after 2 s on failure without building a backlog; drops PCM while retrying |
| `radio_hub` | Per-format fan-out to subscribers; holds the current title | A subscriber with ≥256 queued messages is evicted as a slow listener |
| `radio_listener` | Accept loop and one process per client; parses the request, writes headers, streams audio, frames ICY metadata | Each acceptor owns exactly one socket; HTTP/1.0 responses, `Connection: close` |
| `radio_audio` | `ffmpeg` argv for decode and encode, `stream_start/2` per-listener headers | A new listener never receives a partial first frame |
| `radio_icy` | Response headers and in-band `StreamTitle` framing | Audio always precedes a metadata block; titles are stripped of control characters and `'` |
| `radio_meta` | Display title from `ffprobe` tags, `Artist - Title`, falling back to the filename stem | A probe failure never blocks playback |

Station PCM is fixed at **44.1 kHz, stereo, 16-bit**. WAV is sent as-is; FLAC is
lossless relative to that PCM, not the source file. MP3 is encoded with
`-reservoir 0` so a listener can start at any frame. WAV and FLAC headers are
synthesised per listener in `radio_audio:stream_start/2` because listeners join
mid-track.

## Releases and upgrades

Read `deploy/UPGRADES.md` before touching anything in `scripts/` or `src/*.appup.src`.

- `_build/releases/radio-<version>.tar.gz` is **append-only**. Both build scripts
  hard-fail if the archive already exists. To rebuild an unused version, move the
  old archive out of `_build/releases` first; never delete an installed one.
- Patches must be adjacent (`0.1.1` patches `0.1.0`) and state-compatible.
  `scripts/prepare-upgrade.sh` refuses when `radio_app`, `radio_sup`, the OTP
  version, the module set or `config/` differ from the base. Those need a fresh install.
- There is no `code_change/3` migration. Only changed modules are soft-loaded;
  review state and message compatibility yourself. Never force-purge live code.
- Never extract or run an installation inside `_build`. `scripts/upgrade.sh`
  requires `RELEASE_ROOT` and checks the running node's root before proceeding.
- `scripts/build-release.sh` and `scripts/prepare-upgrade.sh` never modify the
  source tree; `test-release.sh` asserts this.

## Testing policy — overrides global §7

The global rule "do not write tests" does **not** apply here. This project's
EUnit suite drives real `ffmpeg` processes and real TCP sockets on loopback port 0,
which is exactly the live evidence that rule asks for, and `test-release.sh` is
the only proof that the upgrade path works. Therefore:

- `rebar3 eunit` and `rebar3 xref` are the required gate for every change.
- Extend `test/radio_tests.erl` or `test/radio_stream_tests.erl` when a change
  touches config parsing, ICY framing, stream-start alignment, the playlist
  queue, the hub's slow-listener logic or the HTTP surface.
- Extend `scripts/test-release.sh` when a change touches the release or upgrade
  scripts.
- Tests own their sockets and audio. Set `RADIO_LISTEN_PORT=0`, create media in a
  temp directory, and never point a test at a real music library.

## Conventions

- Four-space indentation; `%%%----` banner with a `%% @doc` line at the top of
  each module.
- `-spec` on every exported function. `-ignore_xref` for functions used only from
  the shell or the supervisor child spec.
- Comments explain *why*, not *what*. Existing comments mark real constraints
  (VLC ordering, `ffprobe` argv quirks, sync-word straddling) — keep them.
- All user-visible strings, log lines and error reasons are English.
- Config lives in `config/sys.config` with defaults in `radio.app.src`. Env
  overrides: `RADIO_MUSIC_DIR`, `RADIO_LISTEN_PORT`.
- Keep `README.md` in sync with behaviour: URL table, config keys, shell helpers.
  `deploy/UPGRADES.md` owns the release procedure.
- No new dependencies without a strong reason. `rebar.lock` is intentionally empty.

## Agent skills

`.agents/skills/` holds project-local skills (`grilling`, `grill-me`), mirrored by
symlinks from `.claude/skills/` and `.zcode/skills/` and pinned by
`skills-lock.json`. Edit them in `.agents/skills/` only.
