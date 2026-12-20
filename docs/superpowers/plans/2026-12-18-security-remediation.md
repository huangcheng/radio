# Security Remediation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fix all 28 confirmed findings of audit run-1 (secrets, session lifecycle, body limits, station auth, playlist-file races, cache/zip hardening, stale broadcast, build TLS).

**Architecture:** Targeted fixes at each cited decision point. Dashboard becomes the only durable writer of `.playlists.json`; station control becomes token-gated and fail-closed; sessions get DB-backed revocation.

**Tech Stack:** Erlang/OTP 27+ (stdlib `zip`, `crypto`, `json`), FastAPI/Starlette (existing venv: fastapi 0.168.1, starlette 1.10.0), PyJWT, argon2-cffi, asyncpg, React SPA.

**Spec:** `docs/superpowers/specs/2026-12-18-security-remediation-design.md`

## Global Constraints

- No new OTP or Python dependencies; no lockfile changes.
- Station: four-space indent, `-spec` on exports, English strings. Fresh-install only; do not touch `*.appup.src` or `station/scripts/`.
- Tests own sockets/audio; never point them at a real music library.
- Every station task ends with `rebar3 compile && rebar3 xref && rebar3 eunit` from `station/`.
- Every dashboard task ends with `.venv/bin/python -m pytest -q` from `dashboard/` (tests must pass without Postgres or a live station).
- SPA changes end with `cd dashboard/spa && npm run build`.
- Commit messages: English imperative, body explains why + verification paths. One logical change per commit; commit only the task's paths (`git commit -- <paths>`).
- No operator hostnames, personal paths, or secrets in committed files.

## Review Focus

- Login with a valid account while another username is throttled must still succeed (throttle keyed username+IP, not global).
- Session cookie on plain-HTTP local dev: compose/README must set `RADIO_COOKIE_SECURE=false` explicitly or login silently breaks.
- `current_user` DB recheck adds one query per authed request; a DB outage must 401/503, never allow.
- Station started without `RADIO_CONTROL_TOKEN`: dashboard activation must surface a clear 502/503, not silently succeed.
- A zip member whose central-directory size lies (zip bomb): extraction must stop at the byte cap, not trust metadata alone.
- Concurrent dashboard playlist writes from two requests: no lost update (lock + reload inside lock).

---

### Task 1: Required session secret, safe admin bootstrap, shipped config

**Files:**
- Modify: `dashboard/app/config.py`, `dashboard/app/auth.py`, `dashboard/.env.example`, `docker-compose.yml`, `dashboard/README.md`
- Test: `dashboard/tests/test_auth_config.py` (create)

**Interfaces:**
- Produces: `config.PLACEHOLDER_SECRETS: frozenset[str]`, `config.validate_secret(secret: str) -> None` (raises `RuntimeError`), `auth.PLACEHOLDER_PASSWORDS: frozenset[str]`, `auth.bootstrap_admin() -> None` (unchanged signature). `settings.session_secret` has **no default** (required field). `settings.jwt_ttl_sec` default `86400`. `settings.cookie_secure` default `True`.

- [ ] **Step 1: Failing tests** — `test_auth_config.py`:
  - `validate_secret("")`, `validate_secret("change-me-in-production")`, `validate_secret("dev-secret")`, `validate_secret("x"*31)` each raise `RuntimeError`; `validate_secret("a"*32)` returns None.
  - `Settings` construction without `RADIO_SESSION_SECRET` raises (pydantic validation error): build `Settings(_env_file=None)` under `monkeypatch.delenv`.
  - `bootstrap_admin` with placeholder password (`change-me`, `admin`, `password`) inserts nothing (mock `database.fetchval` → 0, `database.execute` AsyncMock; assert not awaited).
  - `bootstrap_admin` with empty admin env and empty users table calls `database.execute` once with a generated password ≥ 16 chars whose hash verifies via `auth.verify_password`.
- [ ] **Step 2:** Run `pytest tests/test_auth_config.py -q` → FAIL (names missing).
- [ ] **Step 3: Implement** —
  - `config.py`: `session_secret: str = Field(alias="RADIO_SESSION_SECRET")` (no default); `jwt_ttl_sec` default `60*60*24`; `cookie_secure` default `True`; module-level `PLACEHOLDER_SECRETS = frozenset({"change-me-in-production", "dev-secret", "replace-with-a-long-random-string"})`; `validate_secret` rejects empty/placeholder/len<32; call `validate_secret(settings.session_secret)` at module import after `settings = get_settings()`.
  - `auth.py`: `PLACEHOLDER_PASSWORDS = frozenset({"change-me", "admin", "password", "changeme"})`; in `bootstrap_admin`, when env password is placeholder → log error, return; when both admin env empty and count==0 → `secrets.token_urlsafe(18)`, insert, `logger.warning("generated initial admin password for %r: %s (change it after first login)", ...)` once.
  - `.env.example`: secret line commented with `# generate: openssl rand -hex 32`; admin password line commented; `RADIO_COOKIE_SECURE=false` uncommented for local HTTP with a comment to set true behind TLS.
  - `docker-compose.yml`: `RADIO_SESSION_SECRET: ${RADIO_SESSION_SECRET:?set RADIO_SESSION_SECRET (openssl rand -hex 32)}`; `RADIO_ADMIN_PASSWORD: ${RADIO_ADMIN_PASSWORD:-}`; `RADIO_ADMIN_USER: ${RADIO_ADMIN_USER:-admin}`; keep `RADIO_COOKIE_SECURE: "false"`.
  - `README.md`: replace `export RADIO_SESSION_SECRET=dev-secret` / `RADIO_ADMIN_PASSWORD=admin` with generated-secret recipe (`export RADIO_SESSION_SECRET=$(openssl rand -hex 32)`), note generated-password bootstrap, note `RADIO_COOKIE_SECURE=false` for local HTTP.
- [ ] **Step 4:** `pytest -q` all pass. Existing tests import `app.main` → they now need a secret: add `dashboard/tests/conftest.py` setting `os.environ.setdefault("RADIO_SESSION_SECRET", "test-secret-0123456789abcdef0123456789abcdef")` **before** app imports (top of conftest, plain assignment).
- [ ] **Step 5:** Commit `dashboard/app/config.py dashboard/app/auth.py dashboard/.env.example docker-compose.yml dashboard/README.md dashboard/tests/test_auth_config.py dashboard/tests/conftest.py`.

### Task 2: DB-backed session revocation, hardened login/logout

**Files:**
- Modify: `dashboard/app/database.py` (schema + migration), `dashboard/app/auth.py`, `dashboard/app/main.py`
- Test: `dashboard/tests/test_auth_session.py` (create)

**Interfaces:**
- Consumes: Task 1 settings.
- Produces: `users.token_version INTEGER NOT NULL DEFAULT 0` column; `auth.mint_token(username: str, user_id: int, token_version: int) -> str`; `async auth.current_user(request: Request) -> dict` returning `{"id", "username", "token_version"}`; `auth.check_login_rate(username: str, ip: str) -> None` (raises `HTTPException(429)`); `auth.note_login_failure(username: str, ip: str) -> None`; `auth.reset_login_rate(username: str, ip: str) -> None`; `auth.revoke_sessions(user_id: int) -> None` (bumps token_version). `RequireUser` unchanged name.

- [ ] **Step 1: Failing tests** — `test_auth_session.py` (mock `database.fetchrow`/`execute`, no Postgres):
  - `mint_token` embeds `ver` claim; `current_user` with token `ver=0` against row `token_version=1` → 401; missing row → 401; matching → returns dict.
  - `current_user` with expired/garbage token → 401 (existing behavior preserved).
  - Rate limit: 5 × `note_login_failure("u","ip")` then `check_login_rate("u","ip")` raises 429; `check_login_rate("other","ip")` passes; `reset_login_rate` clears.
  - Unknown-user login path calls argon2 verify against a dummy hash (patch `auth.verify_password`, call the login endpoint function directly with mocked `get_user_by_username` → None; assert verify called once and 401 raised).
  - `logout` requires a user (call with valid mocked user → `revoke_sessions` awaited; cookie cleared).
- [ ] **Step 2:** Run → FAIL.
- [ ] **Step 3: Implement** —
  - `database.py` SCHEMA: add `token_version INTEGER NOT NULL DEFAULT 0` to CREATE TABLE; after `conn.execute(SCHEMA)` run `ALTER TABLE users ADD COLUMN IF NOT EXISTS token_version INTEGER NOT NULL DEFAULT 0`.
  - `auth.py`: `mint_token(..., token_version)` adds `"ver": token_version`; module `_DUMMY_HASH = _hasher.hash("radio-dummy-password")` computed once; `current_user` becomes `async def`, after decode `row = await database.fetchrow("SELECT id, username, token_version FROM users WHERE id = $1", claims.get("uid"))`; 401 unless row exists, `row["username"] == claims.get("sub")`, `row["token_version"] == claims.get("ver", 0)`. DB errors propagate as 503 (`HTTPException(503, "auth backend unavailable")`) — never allow.
  - In-memory throttle: `_failures: dict[tuple[str,str], list[float]]`, window 300 s, max 5; `check_login_rate` prunes then raises 429 with `Retry-After` header when ≥5; `note_login_failure` appends `time.monotonic()`; `reset_login_rate` pops.
  - `revoke_sessions`: `UPDATE users SET token_version = token_version + 1 WHERE id = $1`.
  - `main.py` login: `ip = request.client.host if request.client else "?"` (add `request: Request` param); `check_login_rate` first; unknown user → `auth.verify_password(auth.dummy_hash(), body.password)` then same 401; failure → `note_login_failure`; success → `reset_login_rate`, `mint_token(row["username"], row["id"], row["token_version"])`. `LoginBody`: `username: str = Field(min_length=1, max_length=64)`, `password: str = Field(min_length=1, max_length=256)`.
  - `main.py` logout: `async def logout(response: Response, user: auth.RequireUser)`; `await auth.revoke_sessions(user["id"])`; clear cookie.
  - `get_user_by_username` already selects `*`-named columns; add `token_version` to its SELECT.
- [ ] **Step 4:** `pytest -q` pass (fix `test_smoke.py` call sites that pass `_user=` dicts — add `"token_version": 0` where a user dict is constructed).
- [ ] **Step 5:** Commit paths of this task.

### Task 3: Pre-parse body limits (app + edge)

**Files:**
- Create: `dashboard/app/limits.py`
- Modify: `dashboard/app/main.py`, `station/deploy/Caddyfile`, `station/deploy/nginx.conf`
- Test: `dashboard/tests/test_limits.py` (create)

**Interfaces:**
- Produces: `limits.BodyLimitMiddleware` — pure ASGI middleware, constructor `(app, default_max: int = 65_536, upload_max: int = 629_145_600, upload_paths: tuple[str, ...] = ("/api/library",))`. POST/PUT/PATCH to `upload_paths` get `upload_max`, other methods/paths `default_max`. Rejects on `Content-Length` header AND counts streamed `http.request` bytes; over limit → JSON 413 `{"detail":"request body too large"}` without calling the inner app. GET/HEAD/etc pass through untouched.

- [ ] **Step 1: Failing tests** — `test_limits.py` with a minimal ASGI echo app wrapped in the middleware, driven by hand-built scopes/receive/send (no HTTP server):
  - POST `/api/auth/login` with `content-length: 70000` → 413, inner app not called.
  - POST `/api/library` with `content-length: 700_000_000` → 413.
  - POST `/api/library` with `content-length: 1000` and body chunks totaling 1000 → passes through.
  - Chunked (no content-length) POST `/api/auth/login` streaming 70 KB in 8 KB chunks → 413 mid-stream, inner app not called.
  - GET with huge content-length passes (no body semantics).
- [ ] **Step 2:** Run → FAIL.
- [ ] **Step 3: Implement** — `limits.py` per interface; in `main.py` after `app = FastAPI(...)`: `app.add_middleware(BodyLimitMiddleware)`. Caddyfile: inside `handle { reverse_proxy 127.0.0.1:8091 }` add `request_body { max_size 600MB }`. nginx.conf: `client_max_body_size 600m;` in the dashboard server/location block (read the file first; match its structure).
- [ ] **Step 4:** `pytest -q` pass.
- [ ] **Step 5:** Commit paths of this task.

### Task 4: Station control token; remove stream playlist switch

**Files:**
- Modify: `station/src/radio_config.erl`, `station/src/radio_listener.erl`, `station/config/sys.config` (comment only), `dashboard/app/config.py`, `dashboard/app/station.py`, `dashboard/spa/src/pages/playlists.tsx`, `station/test/radio_stream_tests.erl`
- Test: extend `station/test/radio_stream_tests.erl`

**Interfaces:**
- Produces: `radio_config:control_token() -> string() | undefined` (env `RADIO_CONTROL_TOKEN`, else app env `control_token`, else undefined). Station control POSTs require header `X-Radio-Control: <token>`; token undefined → 503 `control_disabled`; wrong/missing → 403 `forbidden`. Dashboard `settings.control_token: str = Field(default="", alias="RADIO_CONTROL_TOKEN")`; `station_client.post_json` sends `X-Radio-Control` header when set. `GET /stream?playlist=` no longer activates (query ignored; stream serves current active playlist).

- [ ] **Step 1: Failing tests** — in `radio_stream_tests.erl`:
  - `start/0`: set `RADIO_CONTROL_TOKEN=test-control-token` (save/restore in Old list).
  - `request/2` gains header list variant `request(Line, Metadata, ExtraHeaders)`; existing calls delegate with `[]`. Control requests pass `["X-Radio-Control: test-control-token\r\n"]`.
  - New asserts in `http/0`: `POST /skip` without header → `403`; `POST /playlist/activate?playlist=all` without header → `403`; with wrong token → `403`; `GET /stream?playlist=nope` → `200` audio headers (no 400 unknown_playlist anymore).
- [ ] **Step 2:** `rebar3 eunit` → new asserts FAIL.
- [ ] **Step 3: Implement** —
  - `radio_config.erl`: export+spec `control_token/0` per interface.
  - `radio_listener.erl`: `parse_headers` accumulates the control header value into the request tuple (extend to `{ok, Method, Path, WantMeta, ControlToken}`); in `serve/1` POST branch, before dispatching `skip`/`activate`, check `authorized_control(ControlToken)` → `true | control_disabled | forbidden`; send 503/403 via new `error_response` clauses. Delete `maybe_activate_from_query/5`; the `{ok, Format}` branch calls `serve_format` directly.
  - `sys.config`: comment documenting `RADIO_CONTROL_TOKEN`.
  - Dashboard: `config.py` adds `control_token`; `station.py` `_request_json` adds the header when non-empty; `playlists.tsx` tip copy → plain `/stream` URL text ("Activation switches the station for everyone; listeners use /stream.").
  - `docker-compose.yml`: station + dashboard get `RADIO_CONTROL_TOKEN: ${RADIO_CONTROL_TOKEN:?set RADIO_CONTROL_TOKEN (openssl rand -hex 16)}`.
- [ ] **Step 4:** `rebar3 compile && rebar3 xref && rebar3 eunit` pass; `pytest -q` pass; `npm run build` pass.
- [ ] **Step 5:** Commit paths of this task.

### Task 5: Single durable writer for .playlists.json

**Files:**
- Modify: `station/src/radio_playlists.erl`, `station/test/radio_tests.erl`, `dashboard/app/playlists.py`, `dashboard/app/main.py`
- Test: extend `dashboard/tests/test_smoke.py`

**Interfaces:**
- Consumes: Task 4 station client header.
- Produces: station `set_active/1` keeps signature but **never writes** the file (validates slug exists, returns ok; comment: dashboard owns durability). `ensure_file/0` unchanged (create-only). Dashboard `playlists.mutate_doc(root: Path, fn: Callable[[dict], dict]) -> dict` — `fcntl.flock` exclusive on `{root}/.playlists.lock`, `load_doc` fresh inside lock, apply fn, `save_doc` with unique tmp (`tempfile.NamedTemporaryFile(dir=root, delete=False)` + `os.replace`), unlock. All mutation endpoints (`upsert_playlist`, `delete_playlist`, `set_active_local`) route through `mutate_doc`. `main.py playlists_activate`: call station **first**, then `set_active_local`; `playlists_delete`: propagation failure → `HTTPException(502)` (not swallowed).

- [ ] **Step 1: Failing tests** —
  - `radio_tests.erl` playlists test: replace `ok = radio_playlists:set_active("chill"), ?assertEqual("chill", radio_playlists:active())` with: capture file binary before, `ok = set_active("chill")`, assert file binary **unchanged**.
  - `test_smoke.py`: `test_playlists_lock_reload` — monkeypatch `playlists.load_doc` to return a stale doc on first call and a fresh doc (with an extra playlist written by "another writer") on the lock-protected reload; after `upsert_playlist`, the other writer's playlist survives in the saved file. `test_save_doc_unique_tmp` — patch `tempfile` usage or assert no `.json.tmp` fixed name is created (assert final file content correct and no leftover tmp files in root).
  - `test_activate_station_first` — call `main.playlists_activate` with mocked `station_client.post_json` raising `StationError`; assert `set_active_local` NOT called (patch it) and 502 raised.
- [ ] **Step 2:** Run both suites → FAIL.
- [ ] **Step 3: Implement** per interface. Station `set_active`: drop the `write/1` call; keep `write/1` only for `ensure_file` default creation. Dashboard lock file `.playlists.lock` excluded from library scans? It is not audio and not `.zip` — `list_tracks` ignores it; station `collect` ignores non-audio. No scan change needed.
- [ ] **Step 4:** `rebar3 compile/xref/eunit` + `pytest -q` pass.
- [ ] **Step 5:** Commit paths of this task.

### Task 6: Private cache, SHA-256 keys, bounded extraction, orphan cleanup

**Files:**
- Modify: `station/src/radio_zip.erl`, `station/src/radio_playlist.erl`, `station/src/radio_decoder.erl`
- Test: extend `station/test/radio_tests.erl`

**Interfaces:**
- Produces: `radio_zip:cache_dir/0` exported (for tests) — creates dir with `file:make_dir` + `file:change_mode(Dir, 8#700)`; if existing dir is world-writable (mode band 8#002 =/= 0) → log error and use a fresh private subdir `radio-cache-<uid>` instead. Cache filename: hex SHA-256 of the full URI (`crypto:hash(sha256, Uri)`) + extension. `radio_zip:ensure_local/1` enforces `?MAX_MEMBER_BYTES = 2_147_483_648` (2 GiB): check `#zip_file.info#file_info.size` from `zip:list_dir` entry first, then extract with `zip:extract(Zip, [{cwd, TmpDir}, {file_list, [Member]}])` and verify extracted file size ≤ cap, delete + `{error, member_too_large}` if over. New `radio_zip:cleanup_all/0`? No — cleanup of orphaned tmp dirs: `purge_cache/0` already removes `tmp-*`; playlist calls `radio_zip:cleanup(Ref)` in its EXIT handler for the finished/killed track and for prefetched refs dropped from the queue.

- [ ] **Step 1: Failing tests** — `radio_tests.erl`:
  - Cache key: `ensure_local` result basename matches `^[0-9a-f]{64}\.flac$`.
  - Private dir: after `ensure_local`, `{ok, FileInfo} = file:read_file_info(radio_zip:cache_dir())`, `FileInfo#file_info.mode band 8#777 =:= 8#700` (include `kernel/include/file.hrl`).
  - Size cap: create a zip whose member's central-directory size field is patched to a small lie while actual content is larger — simpler deterministic test: set env `RADIO_ZIP_MAX_MEMBER_BYTES` override? **Decision: no env override.** Test the cap via a crafted zip: write a zip with a 3 KiB member, then binary-patch the central directory + local header uncompressed-size fields to 1 (lie); extraction must still succeed for small real content — instead test the *metadata* guard: patch size fields to `?MAX+1` via `binary:replace` on the 4-byte little-endian size in both headers; `ensure_local` → `{error, member_too_large}` without extracting. (Test helper `patch_zip_size/3` in the test module.)
  - EXIT cleanup: in `radio_stream_tests.erl` queue test or a new `radio_tests` unit: start playlist with a zip track, `exit(Decoder, kill)` (uncatchable), await next track; assert no `tmp-*` dirs remain under `cache_dir()` and the killed track's cache file is gone.
- [ ] **Step 2:** `rebar3 eunit` → FAIL.
- [ ] **Step 3: Implement** —
  - `radio_zip.erl`: `cache_dir/0` per interface (export + spec); `cache_path` uses `binary:encode_hex(crypto:hash(sha256, Uri))` lowercase; `materialize` checks declared size via `zip:list_dir` before extract and real size after; `extract_member` unchanged tmp-dir pattern (unique integer) — cleanup stays in `after`.
  - `radio_decoder.erl`: remove the outer `after radio_zip:cleanup(Ref)` (playlist owns cleanup now); keep `radio_audio:close` after.
  - `radio_playlist.erl`: in `handle_info({'EXIT', Pid, Reason}, ...)` add `radio_zip:cleanup(Path)` before starting next; in `apply_library`, `radio_zip:cleanup(P)` for each queue path dropped (`Old` member not in `New`); on `{activate, ...}` clean the previous queue's zip refs similarly.
- [ ] **Step 4:** `rebar3 compile/xref/eunit` pass.
- [ ] **Step 5:** Commit paths of this task.

### Task 7: Re-resolve on playlists-file change; surface propagation errors; build TLS

**Files:**
- Modify: `station/src/radio_library.erl`, `dashboard/app/main.py` (delete propagation from Task 5 already 502; verify), `dashboard/Dockerfile`
- Test: extend `station/test/radio_tests.erl` or `radio_stream_tests.erl`

**Interfaces:**
- Produces: `radio_library` state gains `pl_mtime :: undefined | {integer(), integer()}` (mtime+size of `.playlists.json` via `file:read_file_info`); scan publishes when tracks changed **or** playlist-file stamp changed **or** first scan.

- [ ] **Step 1: Failing test** — `radio_stream_tests.erl` new case in `queue/1` style: with station running and a named playlist active, rewrite `.playlists.json` reordering tracks (same catalog); within `scan_interval_ms` (set 200 in start for this test via app env) `radio_playlist:tracks()` reflects the new order.
- [ ] **Step 2:** `rebar3 eunit` → FAIL (stale order).
- [ ] **Step 3: Implement** — `radio_library.erl` per interface; `handle_info(scan, ...)` computes `Stamp = playlist_stamp(Dir)`, compares, publishes on change, stores in state. Dockerfile: delete `PIP_TRUSTED_HOST=mirrors.aliyun.com \` line (keep index URLs).
- [ ] **Step 4:** `rebar3 compile/xref/eunit` pass; `pytest -q` pass. Docker build is network-heavy: verify only that the line is gone and `docker build` is **not** run here (note in commit body; owner builds).
- [ ] **Step 5:** Commit paths of this task.

### Task 8: End-to-end verification (real stack)

**Files:** none committed except fixes found; log to `~/security-audit-skill/radio/run-1/e2e-verification.log`.

- [ ] **Step 1:** Start Postgres via Docker (`postgres:16-alpine`, throwaway, loopback port), generate secrets, start station (`rebar3 shell` with `RADIO_MUSIC_DIR` = throwaway dir with generated FLACs, `RADIO_CONTROL_TOKEN`), start dashboard (`.venv/bin/uvicorn`, env per README).
- [ ] **Step 2:** Drive the real flow with curl + ego-browser: login (generated admin password from log), upload zip, create playlist, activate, verify `/stream` plays it; verify `POST /skip` without token → 403, with token via dashboard → 200; verify `GET /stream?playlist=x` does NOT switch; logout then reuse old cookie → 401; oversized login body → 413; 6 wrong passwords → 429.
- [ ] **Step 3:** Record each check + result in the log; fix anything broken (back through the owning task's test), rerun suites.
- [ ] **Step 4:** Final commit of any fixes; report summary with the log path.