# 01 — Backend root cause: "No OpenCode server found" (v2.5.0 device bug)

Subagent 1/10, read-only audit. All experiments against the **real official
`opencode v2.6.7` linux-x64** binary (GitHub `anomalyco/opencode` release
v2.6.7, tarball SHA-256 verified against release `SHA256SUMS`), isolated
HOME/project, ports 14096–14103, throwaway password. No real secrets below.
Note: `/tmp` (512 MB, shared) filled during download, so the 259 MB binary +
isolated HOME lived in `~/workspace/.oc260-01/` scratch (deleted after);
project files were not touched. `inside.sh` was being edited by sibling
agents during this audit — v2.5.0 behaviour is the baseline, and §7 reviews
the in-progress v2.6.0 watchdog separately.

## TL;DR

The screenshot is **not** a dead server. It is the official SPA, fully
loaded (29 MB WASM), telling us its authenticated first reads failed:
it has **no valid token** for the server it is talking to. In v2.5.0 the
pair code was published **once per watchdog cycle**, codes are
**single-use and expire in 300 s and die on server restart**, and nothing
ever re-published one while the server stayed "healthy" (`/api/info`
200). Any one of: code consumed by a first WebView load that then got
reloaded, code expired during slow proot/WASM start, server restarted
(phantom killer) after publish, or stored token invalidated by a password
change — strands the app forever on that page. Java then **confirmed the
page as good** because its DOM check only looks for `Connect to a server`,
not `No OpenCode server found`, and lifted the loading overlay.

Fix direction (proven below): run **plain `opencode serve` in the tmux
pane foreground** (cwd = project), mint pair codes via **`POST /api/pair`**
(no daemon, no CLI auto-start side effects), gate `web-ready` on a
**canary pair redemption + the SPA's actual first reads**, republish on
demand (repair channel) — never on a blind timer that reloads a working
page — and teach Java to treat `No OpenCode server found` /
`Couldn't load mobile navigation` as a repair trigger, not success.

---

## 1. What each launch mode actually does (proven)

| | `service start` (v2.5.0) | `serve --service` foreground | plain `serve --hostname --port` |
|---|---|---|---|
| Process | daemonizes: `opencode serve --service`, PPID 1, own session, no tty | stays foreground child of caller | stays foreground child of caller |
| Config source | `~/.config/opencode/service.json` {hostname,port,password} | same service.json (flags for port/host ignored in favour of config) | flags + env password |
| State file | `~/.local/state/opencode/service.json` {id,version,url,pid,password} | same, registered | none |
| **cwd / project** | **forced `$HOME`** — `/api/location` = `$HOME`, `/api/project` canonical `$HOME/.config/opencode` | **forced `$HOME`** even when launched from project dir | **caller's cwd** — `/api/location` = project dir ✓ |
| Password | from service.json; auto-generated + written there if absent | same | `OPENCODE_PASSWORD` **or** `OPENCODE_SERVER_PASSWORD` (both proven); username always `opencode` (`OPENCODE_SERVER_USERNAME` ignored); if neither set, auto-generates and **prints it to stdout** |
| `opencode pair` CLI | works | works | **breaks**: pair ignores plain serve, tries to auto-start daemon → port-in-use error (below) |
| `POST /api/pair` | works | works | **works** ✓ |
| Survives parent SIGKILL | yes (already detached) | yes (reparented, still serving) | yes (reparented, still serving) |
| SIGHUP | n/a detached | dies | dies → trap/ignore HUP in watchdog |
| Startup | `service start` returns in 0.56 s, `/api/info` 200 by 0.68 s (x64; arm64/proot slower) | prints `server listening on …` | prints `server listening on …`, info 200 in 0.70 s |
| RSS | ~240 MB after serving SPA assets (144 MB at boot) | same binary | same |

Other proven facts:

- `service start` when already running: idempotent, same PID, rc 0.
- **`service set <anything>` stops the running server and does not restart
  it — even setting the same value.** Proven for port, hostname, password.
  `service status` then prints `stopped` (rc 0!). Any config drift in
  `web_service_configure` therefore kills a healthy server mid-flight.
- `service get` prints `{hostname,port}` **without** password;
  `service get password` prints the password. Config file contains it in
  plaintext (0600). v2.5.0 thus stores the web password in **two** places
  (`$STATE/web-password` + `~/.config/opencode/service.json`), and the
  state file adds a third copy — vault/backup exclusion must cover all.
- **`opencode pair` auto-starts the daemon if none is running** — on a
  **random port** (observed 49374) with an auto-generated password if
  service.json has no port/password configured. Same for ordinary CLI
  commands: `opencode models` and `opencode session list` both auto-started
  the daemon on the configured port. Pair/CLI are never side-effect-free.
- Pair against plain serve owning the service port fails hard:
  `Error: Managed service port 14096 … is already in use by PID …` rc 1,
  no code. This is exactly the v2.5.0 fallback trap: fallback plain serve
  on 4096 + any later `pair` CLI call = error; and a leftover daemon on
  4096 + fallback plain serve = bind failure (v2.5.0 `web_kill_stale`
  required a port token in cmdline, but daemon cmdline is
  `opencode serve --service` with **no port** — it could never kill it).
- SIGKILL the daemon (phantom-killer sim): state file stays behind with
  dead PID; `service status` correctly prints `stopped`; next `pair`
  auto-restarts it on the configured port. Stale state file alone is not
  fatal, but trusting it (pid/url) without a health probe would be.
- Daemon log: `~/.local/share/opencode/log/opencode.log` (watcher/location
  boot lines; location = `$HOME/.config/opencode` in service mode).
- `--server http://127.0.0.1:PORT` + `OPENCODE_SERVER_PASSWORD` env makes
  CLI/TUI attach to a plain serve with **no daemon spawned** (proven with
  `models`; without env it errors `requires a password; set
  OPENCODE_PASSWORD`). This is the correct CLI wrapper in plain mode.

## 2. Pairing, exactly (proven + boot.js source)

- `opencode pair` prints `Links work once and expire in 5 minutes` +
  `http://127.0.0.1:PORT/auth/connect/<22-char code>`.
- **`POST /api/pair`** with Basic `opencode:<password>` →
  `200 {"code":"…","expires_in":300}`. No auth → 401. This is in the
  server's own `/openapi.json` (`server.pair`: "Create a short-lived,
  single-use code"). **No CLI, no daemon, works in every serve mode.**
- Redemption: `GET /auth/connect/<code>` with `Accept: application/json`
  → `200 {"token":"<expiry>.<mac>"}`. No cookie. With
  `Accept: text/html` → `302 Location: /#pair=<code>` (so the raw connect
  link also works in a WebView; SPA then JSON-redeems).
- **Single-use**: second redemption → `401 {"_tag":"UnauthorizedError",
  "message":"Pairing link expired or already used"}`. Invalid code: same
  401. POST redemption: 404. Codes are **in-memory only: a server restart
  invalidates every outstanding code** (proven). Multiple outstanding
  codes coexist fine.
- Token: used **as the Basic password** (`Authorization: Basic
  base64("opencode:"+token)`); Bearer is rejected (401). OpenAPI says so
  verbatim: "session token to use as the password". Expiry prefix =
  issue + **400 days**. Token survives server restart; **password change
  invalidates all tokens** (old token + old password → 401, proven).
  The raw password also works as a token everywhere.
- SPA (`boot.js`, 59 KB, from the real server): extracts `#pair=` /
  `#token=` / `?password=` / `?auth_token=`, strips them from the URL via
  `history.replaceState`, redeems `#pair=` via
  `fetch(<base>/auth/connect/<code>, {credentials:'same-origin',
  cache:'no-store', redirect:'manual'})` with a **10 s timeout**.
  Failure kinds: 401/410 → `expired`, 403 → `forbidden`, 408/429/5xx →
  `retryable`, redirect/non-JSON → `notServer`; stored on
  `window.opencodeInitialPairError`, then it falls back to any stored
  token, else **no token**.
- Token storage: `localStorage["opencode-rune.signin"]` and
  `sessionStorage["opencode-rune.session-token"]`, both
  `{<serverBase>: token}`, persisted **only after first reads verify it**
  (candidate → verified state machine in boot.js). No cookies involved —
  Java's cookie-flush/`markPaired` logic is guarding the wrong thing;
  DOM storage (already enabled) is what matters, and it is per-origin:
  changing port/hostname orphans the stored token.
- SPA first reads (boot.js `startFirstReads`, fired before WASM start):
  `GET /api/project`, `GET /api/session?parentID=null&archived=false&
  order=desc&limit=500`, `GET /api/session/active`, all with
  `Authorization: Basic opencode:<token>`. Then WASM `app.start(server,
  token)`. `/api/info` is **not** a first read.
- Root `/` is public (200, no auth): 12.5 KB shell + `boot.js` 59 KB +
  `app.js` 149 KB + **`app_bg.wasm` 29 MB** (gzip/br negotiated). On the
  S21 FE under proot, first paint is a big download+compile while the
  server (RSS ~240 MB) and WebView renderer compete for RAM — exactly
  when Android's phantom-process/OOM killer strikes detached children.
- `/api/event` is SSE (`server.connected`, heartbeats) — a good
  "really alive" probe if read with a short timeout, a hang if not.
- `Couldn't load mobile navigation` is a WASM string
  (`apps/desktop/src/shell/panels/root_cache.rs` area): secondary fallout
  of the same failed first reads, not a separate bug.

## 3. Reproducing "No OpenCode server found" — conditions ranked

The WASM shows this card ("Checking for server / Nothing answered at
{{address}} / Can't reach OpenCode / No OpenCode server found / Start
OpenCode Desktop, or run: opencode serve --service / Retry") when it
cannot get authenticated answers from the page's server. Proven
server-side equivalents, ranked by likelihood on Arsham's device:

1. **Pair code consumed/expired/dead, server healthy, nobody republishes**
   (v2.5.0 design flaw). Watchdog published once, then only monitored
   `/api/info` every 5 s. Code dies after 300 s, after one redemption, or
   on any server restart. If the WebView's first load redeemed it but the
   page then reloaded (renderer death, Java fresh-pair logic, backoff
   retry, activity recreate) before/without the token persisting — or the
   10 s redeem fetch timed out under proot load and Java reloaded the
   same `#pair=` URL — every later load has no token → first reads 401 →
   screenshot, forever, while backend logs look "healthy".
2. **Server died after SPA load / during WASM compile** (phantom killer
   vs detached daemon, OOM: server ~240 MB + 29 MB WASM compile in
   renderer). First reads / redeem fetch → connection refused →
   `retryable`/`notServer` → same card. v2.5.0 watchdog would restart the
   daemon and publish a fresh pair, but Java only reloads on fresh pair
   mtime **and** its connect-check had already "confirmed" the no-server
   page as OK (see 5), so recovery depended on timing luck.
3. **Password mismatch / token invalidation.** Stored token from a
   previous password (rotation, vault restore of old `web-password` or
   old `service.json`, config drift where `service set password` stopped
   the server and start raced) → first reads 401. Also: health probe
   using `$STATE/web-password` while daemon actually runs with a
   different service.json password → watchdog thinks server is dead,
   `web_kill_stale` can't kill the daemon (no port in cmdline),
   `service start` is idempotent no-op, loop never heals.
4. **Health-flap reload churn.** v2.5.0: one failed 2 s `/api/info` curl
   (busy proot, WASM asset burst) → `web-ready`+pair deleted → republish
   fresh pair → Java sees fresh pair mtime → **reloads the page mid-load**
   → new code consumed, WASM compile restarts → repeat. Never finishes,
   looks like glitching/"Pairing…" forever, then no-server card.
5. **Java detection gap (why user saw it at all).**
   `scheduleConnectCheck` only matches `Connect to a server`; the
   no-server card's text is non-empty and doesn't match → `'ok'` →
   `onWebPageConfirmed()` → overlay lifted, `markPaired()` recorded a
   pairing that never happened. Any backend fix without this Java fix
   still surfaces the card on transient failures.
6. **Wrong cwd/project** — real but *not* this screenshot: service mode
   forces cwd `$HOME`, so the app opens `$HOME/.config/opencode` as the
   project instead of `~/opencodefiles`. User would see wrong/empty
   workspace even when pairing works. Must fix (plain serve does).
7. Port squatter / wrong server on 4096: possible, lower likelihood;
   `/api/info` version+capabilities check (already in in-progress code)
   plus pid/url cross-check covers it.

## 4. Recommended backend (exact design)

**Mode: plain `serve` foreground in the tmux pane.** It is the only mode
with correct project cwd, no config-file password copy, no
`service set` footgun, no detached daemon for the phantom killer to pick
off separately from the pane, and a `wait`able child whose exit the
watchdog sees instantly (no 5 s health polling to notice death). Pairing
via `POST /api/pair`. CLI/TUI wrappers use `--server $WEB_URL` +
`OPENCODE_PASSWORD` env so they never spawn the daemon. Never call
`opencode pair` / `service *` in the hot path (auto-start side effects);
keep them only as a one-time migration cleanup (`service stop` once at
upgrade, then ignore).

Launch sequence (inside.sh watchdog, tmux pane, cwd `$PROJECT`):

```sh
# 0. once per launch: stop any legacy managed daemon, kill stale serve
"$BIN" service stop >/dev/null 2>&1 || true   # migration only
web_kill_stale  # match serve+port AND serve+--service cmdlines
# 1. start foreground server as waitable child, HUP-immune
trap '' HUP
OPENCODE_SERVER_PASSWORD="$WEB_PASSWORD" OPENCODE_PASSWORD="$WEB_PASSWORD" \
  "$BIN" serve --hostname 127.0.0.1 --port "$WEB_PORT" >>"$STATE/web.log" 2>&1 &
WEB_CHILD_PID=$!
# 2. health gate (below) with deadline ~60s, checking child still alive
# 3. mint pair code via API, publish pair file, then web-ready (gen++)
# 4. monitor: wait on child + repair-request poll + slow health hysteresis
```

**Health gate before publishing `web-ready`** — all must pass, in order,
with the password passed via curl stdin config (never argv/logs):

1. `GET /api/info` Basic → 200, body contains `"version"` +
   `"capabilities"`, and `"urls"` contains our URL (identity, not squatter).
2. `GET /` → 200, body contains `shell-skeleton` + `boot.js` (SPA shell).
3. **Canary pair**: `POST /api/pair` Basic → code; `GET
   /auth/connect/<canary>` `Accept: application/json` → 200 token.
   (Consumes only the canary; proves pairing end-to-end.)
4. **SPA first reads with canary token**: `GET /api/project`,
   `GET /api/session?parentID=null&archived=false&order=desc&limit=500`,
   `GET /api/session/active` → all 200 JSON. Also assert
   `GET /api/location` directory == `$PROJECT` (cwd proof).
5. Only then mint the **real** code (`POST /api/pair` again), write
   `web-pair-url` (0600, atomic), then `web-ready` (atomic, gen++).
   If any step fails: do not publish; log step name; restart child with
   backoff. Never publish a code older than a few seconds.

**Monitor / repair:**
- `wait` on child in a loop with 2 s repair-poll ticks; child exit →
  delete ready/pair, restart with backoff + circuit breaker (e.g. 6/10 min
  → keep retrying slower, never give up to a dead page; fallback
  `?password=` URL only if `/api/pair` itself is broken on an old binary).
- Health hysteresis: 3 consecutive failures (≥6 s apart, 3 s timeout)
  before declaring death; a single slow probe must not delete
  `web-ready` or trigger a page reload.
- **Republish pair only on demand**: Java repair request
  (`web-repair-request` = `pair|restart`, rate-limited ≥8 s) or server
  restart. **Not** on a 240 s timer: a fresh pair file makes Java reload
  a working page (freshPair is unconditional), consuming codes and
  restarting WASM compile every 4 minutes. If a timer is kept for the
  not-yet-loaded case, Java must ignore fresh pairs while
  `mWebPageReady` and no repair was requested — and backend should bump
  `gen` only when a reload is actually wanted.
- On repair `pair`: re-run health gate steps 1–4, mint fresh code,
  publish pair+ready with gen++. On `restart`: kill child, full relaunch.

**Java contract (required companion fixes):**
- DOM check must classify `No OpenCode server found`,
  `Couldn't load mobile navigation`, `Connect to a server`,
  `Nothing answered`, `Can't reach OpenCode` as **not ready** → keep
  overlay, write repair request (`pair` first, `restart` if repeated),
  wait for new gen, reload pair URL once per gen.
- Only `markPaired` after a page that is neither connect nor no-server
  card **and** (ideally) `localStorage["opencode-rune.signin"]` contains
  the server key — checkable via `evaluateJavascript`.
- Don't reload on fresh pair while page is confirmed ready and no repair
  outstanding.

**Security notes:** password only in `$STATE/web-password` (0600) + env of
child (visible in `/proc/<pid>/environ` to same-UID only — acceptable on
single-user device; argv would be worse). Pair codes never logged;
`web.log` must scrub `server password …` lines (plain serve prints an
auto-generated password if env is missing — always set env, and filter
that line anyway). Delete/ignore legacy
`~/.config/opencode/service.json` + state service.json password copies at
migration, keep them vault-excluded.

## 5. What to keep from v2.5.0

Localhost-only bind, persistent generated password, pair-first-then-ready
file contract, atomic writes, 0600 pair file, watchdog-in-tmux shape,
`?password=` fallback (proven: boot.js treats it as direct token and
strips it). The mechanism was right; the lifecycle (one-shot code, daemon
mode, info-only health, Java confirmation) was not.

## 6. Evidence index (all reproduced this session)

- Daemon: PPID 1, cwd `$HOME`, cmdline `serve --service` (no port),
  state/config service.json contents, random-port auto-start on `pair`
  with no config, idempotent `service start`, `service set` (same value)
  stops server, status `stopped` rc 0, SIGKILL → stale state + pair
  auto-restart.
- Plain serve: cwd preserved, `/api/location`=project, both password env
  vars work, username fixed, no-env prints generated password, parent
  SIGKILL survival, SIGHUP death, RSS 144→241 MB, info 200 in 0.70 s.
- Pair: CLI format, `POST /api/pair` {code,expires_in:300}, redeem JSON
  token / HTML 302 to `/#pair=`, reuse/invalid 401, restart invalidates
  codes, token = Basic password, Bearer 401, 400-day expiry, password
  change invalidates tokens, pair-vs-plain-serve port collision error.
- SPA: boot.js auth extraction/redeem/storage keys/first-reads, WASM
  strings for the exact screenshot card, asset sizes, SSE first event.
- CLI: `models`/`session list` auto-start daemon; `--server`+env attaches
  without daemon.

## 7. Review of in-progress v2.6.0 watchdog (sibling edits, as read)

Already good: identity+SPA health, kill-stale matches `--service`,
hysteresis, repair channel, circuit breaker, password rotation, logging.
Still to fix per this audit: (a) still daemon mode → wrong project cwd,
`service set` stop-risk, detached-daemon phantom exposure; (b) pair via
CLI (auto-start side effects) instead of `POST /api/pair`; (c) 240 s pair
refresh will reload a working page unless Java gates it; (d) health gate
still lacks canary redemption + first-reads + location assertion;
(e) Java no-server detection not yet present. Switching (a)+(b) to plain
serve + API pair removes most of the failure surface the rest of the
watchdog is compensating for.

Test servers: all stopped/killed; scratch deleted.
