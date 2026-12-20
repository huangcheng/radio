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
export RADIO_SESSION_SECRET=$(openssl rand -hex 32)
export RADIO_COOKIE_SECURE=false  # local plain HTTP only; true behind TLS
# Optional: export RADIO_ADMIN_USER=admin RADIO_ADMIN_PASSWORD=<strong value>
# With no admin password set, a random one is generated and logged once.
uvicorn app.main:app --reload --port 8091

# Terminal D — SPA
cd dashboard/spa && npm install && npm run dev
```

Copy `.env.example` to `.env` and adjust. `RADIO_SESSION_SECRET` is required
(random, at least 32 characters); startup refuses placeholders. Bootstrap
creates the admin user when the `users` table is empty — with no
`RADIO_ADMIN_PASSWORD` set, a random password is generated and logged once.

## Auth

Username/password stored in Postgres (Argon2). Session JWT in an HTTP-only
cookie (`radio_session`). Listening UI stays public; `/api/config/full` and
future admin routes require login.

## Design

Tokens, typography, and login shell follow Janus `dashboard/DESIGN.md`. The
public `/` route is a listening composition, not an ops sidebar.
