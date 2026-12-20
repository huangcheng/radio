# Security remediation design — audit run-1 findings

## Intent

Fix all 28 confirmed findings of the security audit at
`~/security-audit-skill/radio/run-1/FINAL-REPORT.md` (4 high, 14 medium,
10 low). The 6 refuted / not-security records stay untouched. Work happens
directly on `main`, one logical change per commit.

## Goals

- No shipped configuration carries a working credential or signing secret.
- A session dies when the account is removed, the password rotated, or the
  user logs out.
- Unauthenticated callers cannot mutate station state or exhaust dashboard
  resources with request bodies.
- `.playlists.json` has exactly one durable writer (dashboard); no
  load-then-write race resurrects deleted playlists.
- Station cache cannot be poisoned or filled by another local principal or
  by a crafted zip.

## Non-goals

- No new OTP or Python dependencies.
- No hot-upgrade appup work: station changes are fresh-install only
  (per `station/deploy/UPGRADES.md`).
- No multi-user / role model; single-operator system stays single-operator.

## Approaches

Considered: (a) targeted fixes at each cited decision point, (b) a larger
rework moving playlist state into Postgres with the station reading via the
dashboard API. (b) removes the shared-file races at the root but rewrites
the playlist feature and adds a runtime dependency of station on dashboard.
Owner picked (a): smallest effective fixes, keep the file-based design.

## The fixes (owner-approved calls in bold)

1. **Secrets & bootstrap** (findings 1–5, 7)
   - `RADIO_SESSION_SECRET` required: no default; startup refuses empty,
     known placeholders, or < 32 chars.
   - `bootstrap_admin` refuses placeholder passwords; with no admin env and
     an empty users table, generate a random password, log once.
   - Compose uses `${RADIO_SESSION_SECRET:?}` interpolation; `.env.example`
     ships commented placeholders + generation recipe; README stops
     exporting fixed secrets.
2. **Session lifecycle** (8, 19, 20, 21, 24, 28)
   - `users.token_version` column; JWT carries it; `current_user` async,
     rechecks the users row each request.
   - Logout requires auth and bumps `token_version` (revokes all tokens).
   - Login throttle per username+IP (5 failures / 5 min → 429); dummy-hash
     argon2 verify for unknown users.
   - **TTL default 7d → 24h; cookie Secure defaults true** (compose/README
     set false explicitly for plain-HTTP local use).
3. **Body limits** (9, 10) — ASGI middleware caps bodies before parsing:
   600 MB upload routes, 64 KB JSON routes; `LoginBody` fields bounded;
   Caddyfile `request_body max_size`, nginx `client_max_body_size`.
4. **Station auth & CSRF** (13, 14)
   - **Remove `GET /stream?playlist=` switching entirely**; SPA tip updated.
   - Control POSTs require `X-Radio-Control` token (env `RADIO_CONTROL_TOKEN`,
     shared with dashboard); unset → 503 fail-closed. Custom header kills
     cross-site browser control (no CORS on station).
5. **`.playlists.json` single writer** (15–17, 23, 25)
   - Station `set_active` never writes the file (memory only).
   - Dashboard mutations: `fcntl` lock per root + reload inside lock +
     unique tmp name + atomic replace.
   - Activation calls station first, persists only on success.
6. **Station cache & zip** (11, 18, 26, 27)
   - Private cache dir (0700); refuse world-writable cache dirs.
   - SHA-256 cache keys replace `phash2`.
   - Cleanup on decoder EXIT in playlist (killed decoders can't orphan tmp).
   - Decompressed-size cap per member; prefetch cleanup on queue replace.
7. **Stale broadcast & build** (6, 12, 22)
   - Library scan stats `.playlists.json`; re-publish on change even when
     the track set is unchanged.
   - Propagation failures surface to the caller (no swallowed `pass`).
   - Dockerfile drops `PIP_TRUSTED_HOST` (mirror stays HTTPS).

## Verification

Per project policy: `rebar3 compile/xref/eunit`, dashboard `pytest`
(extended for auth/throttle/limits/locking), `spa npm run build`, plus a
real end-to-end pass against a locally running station + dashboard +
Postgres (Docker if no local Postgres).

## Left to the builder

Exact limit values within the stated magnitudes, throttle store shape
(in-memory), lock file placement, log wording, test layout.