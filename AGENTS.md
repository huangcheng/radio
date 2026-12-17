---
description: Project conventions for the radio monorepo — OTP station + Python/React dashboard. Overrides the global AGENTS.md where they conflict; everything else there still applies.
alwaysApply: true
---

# radio — project instructions

Monorepo: Erlang/OTP ICY station (`station/`) and FastAPI + React dashboard
(`dashboard/`). Out of scope: Ultravox, YP directory publishing, HLS.

This file overrides the global `AGENTS.md` only where it says so. Everything in the
global file (language, communication, git, protecting existing work) still applies.

## Monorepo

- Run station tooling from `station/` (`rebar3`, scripts, `deploy/`).
- Dashboard: Python 3.11+ in `dashboard/`, SPA in `dashboard/spa/`.
- No operator/production hostnames in git. Examples use `radio.example.com`.
- Caddy publishes only `/stream*` to the station; other public paths go to the BFF.
- Shared settings: station `GET /config` is source of truth (not duplicated dashboard env).

## Toolchain

- Erlang/OTP **27 or newer** (`maps:from_keys/2`, `lists:uniq/1`, `json`).
- `rebar3`, `ffmpeg`, `ffprobe` on `PATH`. MP3 needs `libmp3lame`.
- Python 3.11+ for the dashboard; 3.8+ is enough for `station/scripts/test-gateways.py`.
- Node 20+ for the SPA build.
- Audio libraries live **outside the repo**. Never add media files.

## Commands

Station (from `station/`):

| Command | What it proves |
|---------|----------------|
| `rebar3 compile` / `xref` / `eunit` | Build, calls, HTTP/ICY suite |
| `python3 scripts/test-gateways.py` | Caddy/nginx forward `/stream*` without buffering |
| `./scripts/test-release.sh` | Release + hot upgrade in a throwaway tree |

Dashboard (from `dashboard/`):

| Command | What it proves |
|---------|----------------|
| `pytest` | BFF unit smoke |
| `cd spa && npm run build` | SPA typecheck + production bundle |

```bash
cd station && export RADIO_MUSIC_DIR=/absolute/path/to/library && rebar3 shell
```

## Station architecture

Data flows: `radio_library` → `radio_playlist` → `radio_decoder` →
`radio_encoder` → `radio_hub` → `radio_listener`. Station PCM is **44.1 kHz,
stereo, 16-bit**. The decoder is the only pacer.

| Module | Owns |
|--------|------|
| `radio_config` | `sys.config` + `/stream?format=` |
| `radio_listener` | HTTP accept; `/stream`, `/status`, `/config` |
| `radio_meta` | `ffprobe` titles for ICY / status |
| `radio_icy` | Headers + `StreamTitle` framing |

## Releases

Read `station/deploy/UPGRADES.md` before touching `station/scripts/` or
`*.appup.src`. Docker image replace ≠ OTP hot upgrade.

## Testing policy — overrides global §7

- Station: `rebar3 eunit` and `rebar3 xref` after every station change.
- Dashboard: extend `dashboard/tests/` for BFF behaviour; keep SPA lean.
- Tests own sockets/audio; never point them at a real music library.

## Conventions

- Station: four-space indent, `-spec` on exports, English user-visible strings.
- Dashboard: follow Janus visual tokens (`DESIGN.md` lineage); listening `/` is
  not an ops sidebar.
- Config: `station/config/sys.config`; env `RADIO_MUSIC_DIR`, `RADIO_LISTEN_PORT`.
- Dashboard env: `RADIO_STATION_URL`, `DATABASE_URL`, `RADIO_SESSION_SECRET`,
  `RADIO_ADMIN_USER` / `RADIO_ADMIN_PASSWORD`.
- No new OTP dependencies without a strong reason.

## Agent skills

`.agents/skills/` holds project-local skills; edit them there only.
