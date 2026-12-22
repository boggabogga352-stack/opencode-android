# 09 — Backend resilience audit (OpenCode APK v2.6.0)

Scope: `run.sh` (3779 lines), `inside.sh` (2607 lines), Java contract points in
`TermuxActivity.java` / `TermuxService.java` / `OpenCodeSetup.java`.
Read-only audit; no code changed. User directive honoured throughout:
**improve the backend, fix problems, add what's needed while working — do not
change mechanisms that work** (installer daemon, vault, download chains,
pair-first-then-ready contract, tmux reattach design all stay).

The two screenshots are the spec for this audit: (1) loading screen clipped
("Pairi…/Conne…"), (2) SPA shell loaded but **"No OpenCode server found /
opencode serve --service"** + "Couldn't load mobile navigation". That second
screen proves the central resilience gap: *the static SPA can load while the
API/session layer is dead, and nothing in the backend detects or heals it*,
because the only health probe is basic-auth `GET /api/info`.

---

## 1. What already works — preserve exactly

- **Pair-first-then-ready contract** (`web_publish_ready`, inside.sh:2068):
  fresh pair link atomically written (600) before `web-ready`; Java loads pair
  once per mtime. Keep file names, first-line formats, permissions.
- **Password handling** (`web_password` 1976, `web_health` 1997): generated
  once, 600, curl config via stdin (never argv/logs), vault/export/backup
  exclusions for `web-password`/`web-pair-url` in run.sh. Keep.
- **tmux lifecycle**: `remain-on-exit off` global+session (2456/2554),
  dead-pane sweep (2476–2500), `read_prompt_pane` clean-exit respawn with
  PID/children/rc/session-age verification (1919), launch-inside lock with
  attach-don't-kill on timeout (2418–2451), creation-race attach (2531).
  This is good, battle-tested code. Only *add* to it (§3.1, §3.4).
- **Installer daemon, vault, multi-source apt/Debian download, checkpointing**
  — untouched by every proposal below.
- **Wake/wifi locks**: `TermuxService` foreground + partial wake + wifi FULL
  from start, re-asserted on `onTaskRemoved`/unbind, manual unlock overridden
  while work runs; run.sh `termux-wake-lock` time-boxed for launch modes only
  (457–466). Keep; only add visibility (§3.8).
- **Crash-loop guard** for TUI exits (run.sh `crash_loop_guard` 3717),
  `auto_repair_fast` stale-lock/temp sweep (3310), `doctor` clock-skew and
  phantom-killer text (2611). Extend, don't replace.

## 2. Findings (severity-ordered)

### F1 [P0] Healthy-server reattach never republishes a pair link
inside.sh:2467 — on reopen, if a tmux session exists and `web_health` passes,
the session is kept and we attach. The watchdog inside is parked in its monitor
loop (2141) and only republishes pair+ready **after the server dies**. So if
the WebView lost its token (app data cleared, WebView storage evicted, pair
code consumed by a previous load that then failed, upgrade changed auth), Java
sees: old `web-ready`, old/consumed `web-pair-url` (mtime already marked
paired in prefs), loads root → connect page / "No OpenCode server found" →
waits for a *newer* pair file that will never come. This matches screenshot 2
exactly and is probably the #1 "it says this error always" cause.
Fix: §4.3 repair-request + §4.2 generation; minimal version: on every launch
that reattaches to a healthy server, request a fresh pair publish.

### F2 [P0] Health probe is one bit: basic-auth `/api/info`
`web_health` (1997): `curl -fsS --max-time 2 /api/info`. It cannot distinguish:
SPA bundle broken/missing, pair endpoint broken, session-token auth broken
(screenshot 2: SPA up, API discovery dead), wrong project/version serving,
server wedged on all routes except info, or *a different process* answering.
Conversely one 2s timeout under proot/GC/load = "dead" → monitor loop exits →
ready+pair deleted → restart → Java reloads. No hysteresis: a slow-but-alive
server flaps, and each flap republishes pair and forces a WebView reload —
visible glitching. Also `curl` missing ⇒ permanently "unhealthy".
Fix: §4.1 tiered health + 3-failure hysteresis.

### F3 [P0] Server logs are thrown away; user cannot diagnose anything
Every service call is `>/dev/null 2>&1`: `service get/set/start/stop`
(2046–2053, 2120, 2136), `pair` stderr discarded (2059). inside.sh has **no
`log()` at all** — web events are `ui_row` to the tmux pane, recoverable only
via `session-history.log` pipe-pane (which the user can't see from the
WebView, and which rotates at 50MB). Where the managed service itself logs
(likely under `~/.local/share/opencode/`) is never surfaced, rotated, or
mentioned. run.sh `opencode-logs` shows only `backend.log`, and its hint
"install log: opencode-logs install" is wrong — `install` is just a grep
filter on backend.log (3618–3621), install.log is never shown.
Fix: §4.5 web.log + log selectors.

### F4 [P1] Stale state survives crash/reboot/upgrade; mtime is the only version
`web-ready`/`web-pair-url` are removed only on trap INT/TERM (2114), watchdog
restart paths, and vault restore (run.sh:1275). Kill -9 / phantom killer /
reboot / force-stop leaves both files: Java trusts existence+mtime and loads a
dead server + consumed pair code behind the overlay until scripts next run.
Watchdog startup removes pair (2108) but **not** ready until health fails
(2118) — a window where Java loads the stale pair/root. Upgrade: the tmux pane
keeps running the *old* inside.sh watchdog from memory; health OK ⇒ reattach
(F1 path) ⇒ new backend fixes never take effect until the server happens to
die. Clock skew makes mtimes lie (future-dated ready looks eternally fresh;
`stamp_age` already treats future stamps as ancient inside.sh:121, but Java
compares raw mtimes). Fix: §4.2 state v2 with generation + boot id + script
hash; clear ready+pair at watchdog start, before health check.

### F5 [P1] Port 4096 conflicts: infinite silent retry, no diagnosis, no escape
If something else holds 4096: `web_health` fails (401/404/refused),
`web_kill_stale` (2004) only kills processes whose cmdline tokens match
`opencode`+`serve`+`4096` — a foreign app is (correctly) not killed, but then
`service start` fails or starts-and-can't-bind; after 2 configure/start
failures it drops to `web_serve_fallback`, whose `serve` also can't bind,
exits, and loops forever with 30s-capped backoff. Java shows loading forever
with no reason. Worse sub-case: health check succeeds against a *stale own
service* whose cmdline doesn't contain `serve … 4096` tokens (managed-service
daemon form unknown) — `web_kill_stale` then can't kill our own zombie, and
`service set password` (which stops the server, 2051) is the only lever.
No `ss`/`netstat`/`/proc/net/tcp` listener check anywhere; no alternate-port
fallback (Java + pair URL + state.json hardcode 4096). Fix: §4.4 port
diagnosis + bounded failure state; alternate port only as last resort with
Java reading URL from state (it already reads first line of web-ready).

### F6 [P1] Watchdog restart logic: unbounded in some paths, one-shot in others
- Configure/start failure: bounded (2 → fallback) ✓.
- Start succeeds but health never comes up in 30s: `continue` loop (2126–2132)
  **never increments `fails`** — infinite configure/start cycle, never reaches
  fallback, backoff caps at 30s, runs forever, battery burn, no degraded state.
- Pair publish failure on a healthy server: immediate permanent fallback
  (2134–2138) even if transient (disk full, race) — and fallback kills the
  managed service first.
- Monitor death: restart after fixed `sleep 1`, no backoff growth, no
  sliding-window circuit breaker; a server that dies every 6s loops forever,
  republishing pair + forcing WebView reloads each time.
- Fallback loop: backoff ✓ but also unbounded, and its `web_ready_watcher`
  publishes ready **without** `auth=pair` and with a `?password=` pair file —
  two different ready-file dialects for Java to guess at.
- Watchdog always returns 130, so pane_cmd records rc=130 and
  `crash_loop_guard` explicitly ignores 130/143 — web crash loops are
  invisible to the only auto-repair trigger that exists.
Fix: §4.3 bounded self-healing loop.

### F7 [P1] Multiple opens / second watchdog races
run.sh launch lock covers `auto` always, but `run`/`shell` on an installed
system deliberately stay lock-free (469–491). inside.sh launch-inside lock
serializes *session setup* (10s), but on lock timeout the second launch may
run `web_serve_watchdog` **directly** (2444/2450) — a second watchdog with no
owner lock: both monitor, both republish pair (invalidating each other's
one-time codes; Java chases mtimes), both restart the service,
`web_kill_stale` in one kills the other's fallback serve. Same for
`oc` in a second Termux session while the app session runs. The watchdog
itself takes no lock. Fix: `lock_acquire web-watchdog` inside
`web_serve_watchdog`; loser becomes attach/wait-only.

### F8 [P1] Update while server running is uncoordinated
`ensure_opencode` (1820) runs on every launch before tmux setup; a second
session can `install_opencode` → `mv -f $BIN.tmp $BIN` (1804) while the
managed service runs the old inode — fine until watchdog restarts it onto a
new binary whose service/pair semantics may differ, mid-session, with no
re-pair guarantee beyond the death path. `opencode-update` and weekly apt
upgrade (tmux itself!) similarly run against the live session. Rollback copy
exists ✓ but nothing quiesces/restarts the web service deliberately after an
update, and nothing records "server binary version ≠ installed version".
Fix: §4.6 update coordination (record serving version in state; after update,
request controlled restart+re-pair; never update from a second session while
watchdog healthy unless forced — defer to next launch).

### F9 [P2] Commands don't know the web server exists
- `status_cmd` (run.sh:2662): no web line at all. `doctor` (2620) and
  `inside_status` (2170): web = "`web-ready` file exists" — stale file ⇒
  "running" lie (F4). `inside_health` (2182): no web check. `verify_cmd`:
  vault/config only. `write_state_json` (2814): same file-existence boolean.
- No `opencode-web` command; no way for the user (or Java) to ask for
  restart / fresh pair / logs without killing the session or reopening.
- `deep_repair` (3398) 7 steps never touch web state: doesn't clear stale
  ready/pair, doesn't stop a wedged service, doesn't re-pair. A user told
  "run opencode-repair" for screenshot 2 gets no web fix.
Fix: §4.5 command surface.

### F10 [P2] Disk-full and clock failure modes are silent
Web state writes are `|| true` everywhere: disk full ⇒ server healthy, pair/
ready never published, Java loads forever, zero log. `web_password` failure is
the only surfaced one. `preflight` disk gates only first install (2588);
`auto_repair_fast` logs <500MB but launch proceeds into the silent-fail path.
Log rotation runs only on launch (`auto_repair_fast`), so a long-lived session
grows `session-history.log` + unknown service logs unbounded between launches.
Clock: `doctor` warns on year<2024 ✓, but pair/ready mtime logic and
`ready_at` have no skew defence on the Java side. Fix: §4.2 generation
(clock-independent), §4.3 degraded reason codes incl. `disk`, watchdog-side
log rotation tick.

### F11 [P2] Battery / phantom killer: protected but invisible
Foreground service + wake/wifi locks are strong, but: locks are effectively
permanent (no unlock by design) with no user-visible state except notification;
battery-optimization exemption is requested at setup but never re-checked in
doctor/status; phantom-killer kills (signal 9) are detected for the *installer*
(`running.pid`/`.prev-killed`, run.sh:493) but a killed *web watchdog/service*
just looks like F4 stale state. The 5s health poll + curl fork forever is
small but nonstop; under Doze with locks held it's fine, without exemption
it's a kill target. Fix: surface lock/exemption state in doctor + web status;
treat boot-id change / watchdog-pid death as first-class restart reason (§4.2).

## 3. Design — function-level plan (additive only)

### 4.1 Tiered health (`inside.sh`, replace body of `web_health`, keep name/signature)
```
web_health_level()  # echoes 0..3, rc 0 iff >= WEB_HEALTH_MIN (default 2)
  L0 tcp:    curl --max-time 2 to /api/info, any HTTP response (not -f)
  L1 info:   basic-auth /api/info 200 + body parses + version field present
             (capture body once, reuse; record serving version)
  L2 spa:    GET / 200 + body contains SPA marker (verify marker against
             real binary once; fall back to content-type text/html + size>0)
  L3 auth:   pair/auth endpoint reachable without consuming a code
             (expected 401/404/405 counts as alive; 5xx/refused = broken —
             VERIFY exact route+status against pinned binary before shipping)
web_health() { [ "$(web_health_level)" -ge 2 ]; }   # compat wrapper
```
- Monitor loop: require **3 consecutive** sub-threshold probes (5s apart)
  before declaring death; 1–2 failures only mark `health=degraded` in state.
  Kills flap-reloads (F2) while real death still heals in ≤15s.
- Cache level+latency+version into web-state (§4.2) each probe; status/doctor
  read cache instead of probing (fast, no password handling on host side).
- Java client ack closes the loop: when DOM check confirms real app UI (not
  connect page), Java writes `web-client-ok` with the generation it loaded.
  Watchdog: no ack within 90s of publish ⇒ republish fresh pair **once**,
  then mark `degraded reason=no-client-ack`. This directly heals screenshot 2
  even if every server-side probe passes.

### 4.2 State v2 — generation, boot id, script hash (keep old files, add lines)
Keep `web-ready` line 1 = URL and `web-pair-url` single line (Java compat).
Append to `web-ready`, and mirror in new `$STATE/web-state` (key=value,
atomic_write, 600):
```
gen=<monotonic int, persisted in $STATE/web-gen, +1 every publish>
boot=<sha256(/proc/sys/kernel/random/boot_id)[:12]>   # changes on reboot
app=<APP_VERSION>  script=<sha256(inside.sh)[:12]>
mode=service|fallback  health=<0-3>  version=<serving opencode version>
pid=<watchdog pid>  restarts=<n in window>  reason=<last restart/degraded code>
ready_at=<epoch>  (informational only; gen is the ordering truth)
```
- Java: compare `gen` instead of mtime for pair/ready freshness (mtime kept
  as fallback for old scripts). Clock skew becomes irrelevant (F4/F10).
- Launch path (inside.sh:2467 block): reattach only if health≥2 **and**
  `script=` matches current inside.sh **and** boot matches; script mismatch
  (upgrade) ⇒ controlled session replace (kill-session + recreate, same as
  existing unhealthy path) so new backend actually runs. Boot mismatch ⇒
  treat ready/pair as stale, delete before Java can load them — also delete
  ready+pair unconditionally at `web_serve_watchdog` entry (fixes F4 window).
- run.sh `auto_repair_fast`: if `web-state` boot ≠ current boot, delete
  web-ready/web-pair-url/web-server.pid (host-side, before Java poll wins
  the race — Java should also ignore ready whose boot≠current once it can
  read boot_id; belt and braces).

### 4.3 Bounded self-healing loop + repair-request channel
`web_serve_watchdog` restructure (same entry, same contract):
- Take `lock_acquire web-watchdog` first (F7); if held by live pid, print
  "already running" and return 0 (attach path handles UX). Release on exit.
- Restart budget: sliding window file `web-restarts` (timestamps); >5 restarts
  /10min ⇒ circuit open: write `web-state health=0 reason=circuit-open`,
  keep probing every 60s, auto-close on health≥2 or repair-request. Java
  loading screen reads `reason=` and shows it + a Retry button (instead of
  infinite spinner) — coordinates with UI agents; backend just publishes.
- Every failure path increments the same counter (fixes F6 infinite
  start-but-never-healthy loop; pair-fail retries 3× with backoff before
  fallback, and fallback is entered with `reason=pair-failed` recorded).
- Backoff: 1,2,4,…30s + jitter, reset only after 60s continuously healthy.
- **Repair-request**: Java/user writes `$STATE/web-repair-request`
  (`action=repair|restart|republish-pair`, `nonce=<rand>`, atomic). Watchdog
  monitor sleep becomes 1s ticks ×5 checking for the file; executes, deletes,
  writes `web-repair-ack` with nonce+result+new gen. Java triggers:
  connect-page seen with no fresh pair (F1!), load error ×2, user Retry tap.
  This is the missing Java→backend channel; today Java can only wait.
- Watchdog exit code: return 0 on clean stop, 75 on circuit-open/degraded,
  never blanket 130; pane_cmd already records rc — extend `crash_loop_guard`
  to count rc=75 / repeated web restarts toward lite repair (F6).

### 4.4 Port-conflict handling
- `web_port_owner()`: parse `/proc/net/tcp{,6}` for LISTEN :4096 (0FA0 hex),
  map inode→pid via /proc/*/fd (best-effort under proot; may only see own
  processes — that's still enough to tell "ours" from "foreign/invisible").
- Before `service start`: if health L0 responds but L1 auth fails and owner
  isn't ours ⇒ `reason=port-conflict`, do **not** kill foreign process, do
  not loop: publish degraded state, retry probe every 60s, surface in
  status/doctor/Java reason line. If owner is ours but wedged ⇒
  `service stop`, verify port free (≤5s), `web_kill_stale` as today, start.
- Alternate port (4097…) only if conflict persists across a repair-request
  AND Java is confirmed reading URL from web-ready line 1 everywhere
  (pair URL is built from `$WEB_URL`, so scripts already parameterize;
  audit hardcoded 4096 in Java/run.sh state.json/status strings first).
  Default: stay on 4096, fail loudly — predictability beats cleverness here.

### 4.5 Logs + commands (what the user needs while working)
- `web_log()` in inside.sh → `$STATE/web.log` (timestamped, rotate at 2MB
  copy-truncate like run.sh `rotate_logs_inner`; never log password/pair code).
  Log: watchdog start/stop, health transitions, restart+reason, pair
  publish (gen only), service start/stop rc, port owner verdict, repair
  requests. Capture `service start/stop/set` and `pair` stderr into web.log
  (redact pair code via sed before writing) instead of `/dev/null`.
- Locate managed-service log dir from the real binary once (check
  `~/.local/share/opencode/log/`), tail-merge into `opencode-web logs`,
  add size cap/rotation for it in watchdog tick (F10).
- New command `opencode-web` (wrapper in OpenCodeSetup.WRAPPERS +
  run.sh MODE `web`, host-side, no Debian login needed for read paths):
  - `opencode-web` / `status`: state file + cached health + gen + restarts
    + reason + serving vs installed version + lock holder. Truthful, unlike
    file-existence checks.
  - `opencode-web restart|pair`: write repair-request, wait ≤30s for ack,
    print result. Works even when tmux/WebView is the broken part.
  - `opencode-web logs [n]`: web.log + service log tail, pretty viewer.
  - `opencode-web doctor`: L0–L3 probe live (via login_debian web-probe
    mode reusing `web_health_level`), port owner, disk, clock, battery
    exemption hint.
- Fix existing surfaces to read web-state: `status_cmd` gains web line;
  `doctor`/`inside_status`/`inside_health`/`write_state_json` use
  health+gen+reason, "stale (previous boot)" when boot mismatches;
  `opencode-logs web|install|service` selectors actually open those files;
  `help_cmd` + `inside_help` list `opencode-web`.
- `deep_repair`: add step "Web": clear stale ready/pair, stop wedged
  service, write repair-request restart, verify health≥2 + fresh gen
  (renumber to 8 steps; keep other 7 identical).

### 4.6 Update coordination
- `ensure_opencode`: if web-state shows healthy watchdog and this launch is
  not the session owner, skip non-forced update, log "deferred to next
  launch" (forced `opencode-update` still works but then writes
  repair-request restart so service+pair move to the new binary deliberately,
  with ack wait and rollback-copy already in place).
- Record `version=` (serving, from L1) vs installed; mismatch shown in
  status/doctor as "restart pending", auto-healed by repair-request on next
  app open if gen's script/app changed (§4.2 covers the script half).

### 4.7 Disk / clock / battery hardening (small, targeted)
- Web publish failures stop being `|| true`-silent: on atomic_write failure,
  web_log + `reason=disk` degraded state (best-effort write to a preallocated
  tiny file), Java reason line shows "storage full — opencode-clean".
- Watchdog hourly tick: rotate web.log/service logs, check free disk
  (<300MB ⇒ log + degraded hint, never kill server), re-assert state file.
- Doctor/status: battery-optimization exemption + wake-lock held state;
  phantom-kill hint already in doctor — also surface `reason=prev-killed`
  in web-state when boot/pid checks show the watchdog died ungracefully.

## 5. Diagnostics bundle (no secrets, shareable)
`opencode-web doctor --bundle` (and Java long-press on loading screen later):
tar.gz to `/sdcard/Download/opencode-diagnostics-<stamp>.tar.gz` containing
web-state, web.log tail 500, backend.log tail 200, install.log tail 200,
doctor output, versions (app/opencode/Android), disk/battery/clock, tmux
pane list, port-owner verdict, restart history — with a hard redaction pass
(sed out `web-password` value, `#pair=…`, `?password=…`, auth.json paths
never included; reuse existing vault/export exclusion lists). This is what
Arsham sends instead of screenshots next time.

## 6. Implementation order (each step independently shippable/testable)
1. web.log + stop discarding service/pair stderr; `opencode-logs` selectors.
2. State v2 (gen/boot/script/reason) + clear stale at watchdog entry +
   run.sh boot-mismatch sweep; Java gen comparison.
3. Repair-request channel + Java triggers (connect page ⇒ republish-pair).
   ← fixes screenshot 2 even before health tiers land.
4. Tiered health + hysteresis + client-ack republish-once.
5. Watchdog lock, restart budget/circuit breaker, unified failure counting,
   exit codes + crash-loop integration.
6. `opencode-web` command + status/doctor/health/verify/state.json truthfulness
   + deep_repair web step.
7. Port-owner diagnosis + degraded surfacing; update coordination;
   diagnostics bundle.

## 7. Tests to add (extend existing e2e/gates style)
- Sim: healthy server + consumed pair + reopen ⇒ fresh pair published (F1).
- Sim: /api/info OK but / 500 ⇒ health=1, degraded, restart after 3 probes.
- Sim: one 3s probe timeout then OK ⇒ no restart, no pair republish (flap).
- Sim: stale ready/pair with old boot ⇒ deleted before load; gen increments.
- Sim: foreign listener on 4096 ⇒ reason=port-conflict, no kill, no loop.
- Sim: server dies 6×/10min ⇒ circuit opens, reason published, repair-request
  closes it. Second watchdog ⇒ exits 0, single pair publisher.
- Sim: disk-full state dir (tmpfs cap) ⇒ reason=disk, server untouched.
- Gate: no `>/dev/null 2>&1` on service/pair calls; web.log contains no
  password/pair-code patterns; bundle redaction grep clean.

## 8. Explicitly NOT changing
Installer daemon/state machine, vault snapshot/restore + exclusions, apt/
Debian multi-source download, pair-first-then-ready + file names/permissions,
tmux session name/reattach/read-prompt logic, wake/wifi lock policy,
password generation/storage, fallback `serve` mode (only its ready-file
dialect gets unified `auth=password-fallback` + gen lines).
