# Radio dashboard

Python FastAPI BFF + React (TanStack Router) listening UI. Talks to the OTP
station over the private network; Caddy only publishes `/stream*` to the station.

## Layout

| Path | Role |
|------|------|
| `app/` | FastAPI: `/healthz`, `/status`, public `/config`, `/metrics`, `/api/auth/*` |
| `spa/` | Vite + React listening page and login |

## Local development

```bash
# Terminal A — station (from repo root)
cd station && export RADIO_MUSIC_DIR=/path/to/music && rebar3 shell

# Terminal B — Postgres (or use docker compose up postgres)
# Terminal C — API
cd dashboard
python3 -m venv .venv && source .venv/bin/activate
pip install -e ".[dev]"
export RADIO_STATION_URL=http://127.0.0.1:8000
export DATABASE_URL=postgresql://radio:radio@127.0.0.1:5432/radio
export RADIO_SESSION_SECRET=dev-secret
export RADIO_ADMIN_USER=admin RADIO_ADMIN_PASSWORD=admin
uvicorn app.main:app --reload --port 8091

# Terminal D — SPA
cd dashboard/spa && npm install && npm run dev
```

Copy `.env.example` to `.env` and adjust. Bootstrap creates the admin user when
the `users` table is empty.

## Auth

Username/password stored in Postgres (Argon2). Session JWT in an HTTP-only
cookie (`radio_session`). Listening UI stays public; `/api/config/full` and
future admin routes require login.

## Design

Tokens, typography, and login shell follow Janus `dashboard/DESIGN.md`. The
public `/` route is a listening composition, not an ops sidebar.
