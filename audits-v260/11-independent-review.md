# Independent review — OpenCode APK v2.6.0

Scope: `TermuxActivity.java` web state machine, `inside.sh` web watchdog/fallback,
`run.sh` `web_cmd`/installer labels/vault exclusions. Read-only review; claims
checked against code and the real SPA `boot.js` in `.oc-test/`.

## Verdict: DO-NOT-SHIP (until H1 + H2 fixed)

The v2.5.0 fail-open is genuinely fixed (bad markers, positive proof, pair
refresh, repair channel, origin pinning, 600/atomic state files, vault
exclusions all present and correct in shape). But two reload/restart loops
remain in exactly the failure class that stranded the user on device, plus a
monitor blind spot. All three are small, local fixes.

## HIGH

### H1. Slow first boot can be reload-looped forever (unknown-25s + fresh-pair interrupt)

- `TermuxActivity.java:2213-2223` — covered probe `unknown` for >25s calls
  `onWebBadPageSeen("unknown")`, which requests a fresh pair
  (`:2148-2155`); poll then loads the new pair URL (`:1907-1914`),
  restarting SPA boot from zero.
- `TermuxActivity.java:1925-1931` — poll's `freshPair` branch ignores
  `mWebLoadInFlight`: any newly published pair (repair, 240s refresh,
  healthy-reattach request) immediately reloads over an in-flight
  pair/root load. Same for `serverRestarted` at `:1932-1937` (ready hash
  changes on every pair refresh because `gen=`/`ready_at=` change).
- If first-boot WASM compile + first reads on the phone exceed ~25s
  (plausible cold, under proot load), each attempt is killed at 25s and
  restarted; cache may eventually save it, but nothing guarantees progress.
  This is a strand-on-loading loop.
- Fix: (a) never load pair/root while a load is in flight unless
  `mWebAwaitingPair`; defer the fresh pair until the current load resolves
  bad/unknown past a deadline. (b) Raise unknown deadline to 60–90s, or
  only treat unknown as bad when there is also no token *and* no DOM
  progress between probes. (c) Track `loadStartedAt`; enforce a minimum
  dwell before any reload.

### H2. Fallback repair `pair` restarts the service instead of pairing

- `inside.sh:2152-2179` — `web_repair_poll` handles `pair` via
  `web_publish_ready`, which mints via `POST /api/pair`
  (`:2097-2116`). Fallback mode exists precisely because that API is
  broken, so mint fails → `web_repair_poll` returns 2 → fallback monitor
  breaks (`:2334-2335`), stops the service (`:2359`), restarts it, and
  re-publishes via CLI pair.
- Every Java bad-page/unknown repair in fallback therefore causes a full
  service restart cycle (ready file removed, Java re-covers, boot restarts).
  Combined with H1's 25s unknown timer this can loop indefinitely in
  fallback and never finish booting.
- Fix: make repair mode-aware. In fallback, `pair` must publish via the
  same CLI-pair/`?password=` path used at `:2314-2325` (extract a
  `web_fallback_publish_pair` helper and call it from the fallback monitor
  instead of the shared `web_repair_poll`, or pass a mode flag). A pair
  repair must never restart a healthy fallback server.

## MEDIUM

### M1. Monitor never re-covers on unknown / connect-endpoint / non-local URL

- `TermuxActivity.java:2175-2182` — monitor probe returns silently (no
  reschedule, monitor chain dies) if current URL is non-local or the
  connect endpoint; `monitor=true` explicitly skips `onWebBadPageSeen`
  for the connect endpoint.
- `:2207-2225` — monitor `unknown` reschedules forever. A revealed page
  that degrades to blank/token-cleared/shell-less (not matching a bad
  marker) stays revealed and broken with no repair.
- Fix: count consecutive monitor unknowns; ≥3 → `onWebBadPageSeen`.
  Treat connect endpoint as bad in monitor too (one probe is enough; it
  is never a legitimate revealed state). Reschedule or re-cover on
  non-local URL instead of dying.

### M2. Stale repair request + stale retry timer interrupt fresh pairing

- `inside.sh:2190` clears `web-repair-request` only at watchdog start.
  A `restart` requested during the up-to-45s start wait (Java main-frame
  failure, `TermuxActivity.java:2274`) is not polled until the monitor
  loop, then honoured immediately after `web_publish_ready start` —
  killing the just-started server mid-pairing. Same for a `pair` request
  (republish → H1 interrupt).
- `TermuxActivity.java:318-331` — `mWebRetryRunnable` checks only
  `mWebPageReady`/`mWebAwaitingPair`, not `mWebLoadInFlight`. A retry
  scheduled after a main-frame failure can fire after poll has loaded a
  fresh pair and reload root over it.
- Fix: backend clears/ignores repair requests older than the current
  `web-ready` publish (clear the file right after `web_publish_ready
  start`, before entering monitor). Java cancels retry callbacks in
  `loadWebUrl` and guards the runnable with `!mWebLoadInFlight`.

### M3. Background callback resurrection after onPause

- `TermuxActivity.java:2230-2240` — connect checks are anonymous
  `postDelayed` lambdas; `onPause` (`:579-589`) removes poll/retry/monitor
  but cannot remove these. A lambda firing while paused probes, and a bad
  result calls `onWebBadPageSeen`, which re-posts the poll runnable —
  the 500ms poll loop, loading animations, repair requests and page loads
  then run indefinitely in the background.
- Fix: named `Runnable` field for connect checks removed in
  `onPause`/`onDestroy`, or a `mWebPaused` flag checked at the top of
  poll/probe/`onWebBadPageSeen` (poll must not repost while paused).

### M4. Probe token is not bound to the current origin

- `TermuxActivity.java:2168-2172` — `tok` is any non-empty
  `localStorage["opencode-rune.signin"]`, which is a JSON map keyed by
  server base. A stale token for another origin/port plus shell evidence
  (or merely body text >80 chars) returns `good` even if the current
  server rejected auth and rendered a non-marker error page. Residual
  fail-open.
- Fix: parse the JSON and require a key containing `127.0.0.1:4096`;
  drop the `tok && body>80` branch or require shell evidence too.

### M5. Circuit breaker counts repair restarts → wrong-cwd fallback

- `inside.sh:2269-2282` — every monitor exit increments `restarts`,
  including Java/user-requested `restart` repairs. Six repair restarts in
  10 minutes (e.g. user tapping Retry, repeated bad pages) trips the
  breaker into managed-service fallback, which serves `$HOME` instead of
  `~/opencodefiles` — silently changing the user's project.
- `inside.sh:2296` — fallback also accepts an already-healthy server
  with no canary/cwd verification, so a leftover daemon on `$HOME` is
  adopted as-is.
- Fix: count only crash/health-failure restarts toward the breaker
  (`restart=1` from repair should not count, or count separately with a
  much higher cap). Run `web_canary` in fallback before first publish;
  if location ≠ `$PROJECT`, kill and reconfigure.

### M6. Password can be sent to a localhost port-squatter

- `TermuxActivity.java:2303-2315` — HTTP-auth handler checks host
  `127.0.0.1` only; Android gives no port, so a subresource auth
  challenge from another localhost port receives the web password.
- `inside.sh:2035-2037,2103-2105` — health/mint curl sends the password
  to whatever listens on 4096 before identity is proven; the
  version/capabilities check only validates the *response*. Another app
  binding 4096 while the server is down harvests the persistent password
  (rotation does not help if it is present at the next health check).
- Mitigation is hard on localhost; at minimum note it as accepted risk.
  Stronger: verify the listening socket owner PID via `/proc/net/tcp`
  before first authenticated request after a cold start, and only answer
  HTTP auth while a main-frame load to the pinned origin is in flight.

## LOW

- **Pair-refresh clock drift** (`inside.sh:2249-2256,2331-2349`):
  `pair_age` advances 2s per tick regardless of real elapsed time; slow
  health curls (up to ~6s) make refresh land well past the 300s code
  expiry under load. Use epoch timestamps (`last_publish_at`).
- **Rate-limit drops are silent and miscounted**: backend returns 0 when
  rate-limited (`inside.sh:2160-2163`), so monitors reset `pair_age`
  as if a pair was published; Java advances `mWebRepairStage` even when
  `requestWebRepair` dropped the request (`TermuxActivity.java:1492-1495`
  vs `:1920-1924,2148-2155`), skipping escalation steps.
  `opencode-web restart|pair` (`run.sh:3043-3046`) reports success even
  when no watchdog is running or the request will be rate-limited.
- **Log injection via repair file** (`inside.sh:2161`): rate-limit branch
  logs the unvalidated `action` (whole first line, spaces stripped).
  Validate against `pair|restart` before logging; log the enum only.
- **Retry button lingers** (`TermuxActivity.java:2033-2058,2062-2069`):
  after the native error card, a fresh pair load leaves Retry visible
  over the pairing screen (covered-for >45s keeps it shown); tapping it
  restarts the server mid-pair. Hide Retry on any new load. Also
  `mWebCoveredSinceMs` is not reset when a new cover phase begins after
  a fade-out race, so Retry can appear instantly.
- **Good-probe carry-over** (`TermuxActivity.java:2198-2206`):
  `mWebGoodProbes` is not reset in `loadWebUrl`; one good from a previous
  page + one from the new page confirms with effectively a single probe.
  Reset counters in `loadWebUrl`.
- **Version-change reload** (`TermuxActivity.java:1886-1895`): version is
  recorded before the reload and `mWebReadyHash` is not updated, so the
  next poll sees `serverRestarted` (and possibly a fresh pair) and can
  reload again over the version reload (H1 class). Set
  `mWebReadyHash = readyHash` before returning. No loop if version is
  stable; flapping ready versions would reload each flap while revealed.
- **Fallback publish is best-effort** (`inside.sh:2319-2329`): pair/ready
  write failures are ignored (`|| true`) and ready is published even if
  the pair file is stale/absent; ready also lacks `version=`, so Java
  never cache-clears in fallback. Fail the iteration instead.
- **Password rotation as a side effect** (`inside.sh:1997-2027`):
  `web_password` is called from health/status paths
  (`:2371,2423,2731`); `opencode-web status`/reattach checks can rotate
  the password under a running server, invalidating its tokens and
  making health report "not running". Rotation should happen only in
  the watchdog start path. Marker-write failure (`:2022`, `|| true`)
  re-rotates on every launch.
- **`web_kill_stale` collateral** (`inside.sh:2050-2078`): token match
  kills any same-user process whose cmdline contains `opencode`, `serve`
  and the port/`--service` (including a daemon on a different port, or
  an editor/grep with those words); unquoted `$cmd` also glob-expands.
  Acceptable for a single-purpose app, but `--service` should also
  require evidence it is *our* service.
- **Restore exclusions** (`run.sh:1299-1306`): vault snapshot excludes
  `web.log`/`web-server.log`/`service.json`/pair/password correctly, but
  restore does not exclude `web-server.log`/`web.log`/`web-repair-last`
  from an old snapshot; a restored `web-server.log` could contain a
  fallback `?password=` URL. Add them to the restore exclude list and
  the post-restore `rm` sweep.
- **Gen reset hash collision** (`inside.sh:1982,2140`): `WEB_GEN`
  restarts at 0 per watchdog process; a restart within the same second
  with same reason/version produces an identical ready hash, so Java
  sees no `serverRestarted`. Pair freshness still covers pairing; add
  the watchdog PID or a nonce to ready to be safe.
- **Resume re-verify delay** (`TermuxActivity.java:574,2249-2253`):
  monitor is scheduled 4s after resume and needs 2 bad probes, so a
  page that degraded while backgrounded is visible for ~8s. Schedule an
  immediate probe on resume.
- **Poll runs forever** (`TermuxActivity.java:312-317`): poll reposts
  even when overlay is null/not installed/invalid state (500ms wakeups
  in terminal mode). Gate repost on `mWebMode || installed`.

## Checked and OK

- **`?password=` fallback probe**: proven against real `boot.js` —
  `?password=` becomes `directToken`, is used as the auth candidate
  (`verified:false`), and after first reads confirm it, `saveStoredToken`
  persists it to `localStorage["opencode-rune.signin"]`. The DOM probe's
  token requirement is therefore satisfied in password mode; no probe
  change needed for this. (Caveats: password transits the initial URL —
  stripped via `history.replaceState`, history cleared on confirm at
  `TermuxActivity.java:2107-2109` — and may appear in `web-server.log`,
  which is vault-excluded; see restore note above.)
- Bad-marker list covers the screenshot pages; unknown is never success
  while covered; two good probes required; confirmed page ignores pair
  refresh/ready churn (`:1938-1943`) — refresh cannot reload a working
  page. Awaiting-pair escalation (pair → restart → native error) exists
  and is time-bounded, subject to the rate-limit note above.
- Origin pinning for loads/pair files, external-URL scheme allowlist,
  mixed-content/file-access off, renderer-death recreation, destroy
  cleanup (generation bump invalidates in-flight probes), restore-state
  distrust.
- Backend: pair-first-then-ready, atomic 600 state files
  (`atomic_write` mktemp+chmod 600), password via env/curl-stdin never
  argv (except fallback `service set password` argv and `service.json`
  at rest — both known, vault-excluded), canary proves redeem + first
  reads + project cwd before ready, health hysteresis (3 fails),
  trap kills child and removes ready/pair, tmux reattach upgrades
  pre-v2.6 watchdogs (`gen=` check, `inside.sh:2736-2745`) and requests
  a fresh pair on healthy reattach.
- `run.sh`: `web_cmd` is enum-only and secret-free; installer stage
  labels are display-only with stable state keys (`:774-777`); plain
  mode honours `NO_COLOR`/non-tty (`:623,800-803`); vault/backup/export
  exclusions cover `service.json`, pair, password, repair, web logs.

## Required before ship

1. H1: no reload over an in-flight load; unknown deadline ≥60s or
   progress-aware.
2. H2: fallback `pair` repair publishes via CLI/password path, never
   restarts a healthy fallback server.
3. M1: monitor re-covers on repeated unknown and on connect endpoint.

M2–M6 and lows are safe to fix in the same pass (all small) but do not
individually block if H1/H2/M1 land and are re-tested.
