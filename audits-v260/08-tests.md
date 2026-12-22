# 08 — Tests/gates audit (OpenCode APK v2.6.0)

Scope: `tests/run_tests.py` (291 lines), `tests/e2e_install_sim.py` (751),
`tests/test_v222_gates.py` (800), `verify_apk.py` (530), and the code they
were supposed to protect: `TermuxActivity.java` (2536), `inside.sh` web
block (1976–2150), `run.sh`. Read-only audit; only this report written.

**Verdict: the v2.5.0 suite is a good installer/packaging suite and a
non-existent WebView/SPA suite.** Every layer that failed on device —
real `opencode` service semantics, pair-code redemption, SPA DOM text,
Java overlay state machine, loading-screen layout — is either stubbed
into always succeeding or not read by any test at all. The fix is not
"more checks of the same kind"; it is one real-binary integration test,
failure-mode sim cases, and static gates over the Java source **and**
the shipped dex. Exact test names/assertions for the integrator are in
§3–§6, mapped to files. Hard rule for all of them: **each new gate must
FAIL on v2.5.0 source/APK** (except preserved-invariant gates, marked
♻), otherwise it proves nothing — same standard `test_v222_gates.py`
set for v2.2.1.

## 1. Reproduced baseline (2026-12-23, this VM, unmodified tree)

| Suite | Command | Result |
|---|---|---|
| unit/static | `python3 tests/run_tests.py` | **71 passed, 0 failed** (8.6s) |
| APK gates | `python3 tests/test_v222_gates.py dist/OpenCode-CLI-v2.5.0-arm64.apk --expect-version 2.5.0 --strict-assets --sim --allow-classes8` | **80 passed, 0 failed, 0 warnings** (7.5s) |
| e2e sim | `python3 tests/e2e_install_sim.py` | **40/40 checks passed** (61.6s) |

So the shipped counts are real and reproducible — and the device still
showed (a) clipped loading text "Pairi…/Conne…" and (b) the SPA error
page "No OpenCode server found / opencode serve --service" +
"Couldn't load mobile navigation" revealed to the user. §2 is why
green meant nothing for those two screens.

## 2. Why the tests missed it — five root causes

### RC1. The stub `opencode` cannot fail the way the real one does
`e2e_install_sim.py` `_inside_stubs()` installs a fake binary whose
entire web behaviour is file flags:

- `service start` = `touch sim-service-running`, then a background
  subshell waits for `web-pair-url`+`web-ready`, captures them, and
  **kills the watchdog** (`kill -TERM "$wpid"`). So the monitor loop
  (`inside.sh:2141` `while web_health; do sleep 5; done`) is never
  exercised past its first iteration: server death after ready,
  restart, fresh-pair-on-restart, health flapping — zero coverage.
- Health is not HTTP: the `curl` stub answers `/api/info` with
  exit 0 iff the flag file exists. No status codes, no auth check
  (wrong password still "healthy"), no SPA HTML, no JS bundle.
- `pair` always succeeds and always prints the same code
  (`SIMPAIRCODE123456`). The code is **never redeemed**: no
  `/auth/connect/CODE` request, no cookie, no expiry, no
  single-use/consumed-code case, no invalid-code case. The one
  interaction the whole v2.5.0 design exists for is asserted only as
  "a file containing `#pair=SIMPAIRCODE123456` was written, mode 600".
- `service get/set` echo canned JSON; config drift, `service set`
  stopping a running server, port already bound, daemon dying
  between `service start` returning 0 and first health probe — all
  unrepresentable in the stub.
- The `tmux` stub runs the session command **synchronously in the
  foreground** and `has-session` is a flag file. Reattach-to-healthy-
  session (audit 09 F1: reopen never republishes a pair link — the
  probable screenshot-2 cause) cannot even be expressed: case 4
  explicitly deletes `tmux-session` + `sim-service-running` to force
  a fresh cycle, i.e. the sim tests the one path that works and
  deletes the state that breaks.

### RC2. No test reads the Java at all
`grep TermuxActivity tests/` hits only two dex class-name checks
(`test_v222_gates.py:419-424`: WebViewClient inner classes exist,
inner-class count ≥21). Nothing reads `TermuxActivity.java`, nothing
scans dex strings. Consequences, all invisible to the suite:

- **DOM-check strings**: `scheduleConnectCheck()` treats a page as
  the connect page only if `innerText` contains
  `'Connect to a server'`. The actual device error page contains
  "No OpenCode server found", "opencode serve --service",
  "Couldn't load mobile navigation" — none of which the Java looks
  for (verified: those strings appear nowhere in
  `TermuxActivity.java`). Worse, the check **fails open**: non-empty
  text at attempt ≥1 ⇒ `onWebPageConfirmed()` (overlay lifts), and
  even 8 consecutive `empty` results ⇒ confirmed. Any SPA error page
  with text that isn't the one magic string is revealed by design.
  A one-line grep gate would have caught the missing strings.
- **Loading layout**: `loadingBox` is `WRAP_CONTENT × WRAP_CONTENT`
  (`TermuxActivity.java:1557-1559`), both TextViews added with no
  LayoutParams (wrap-content width), horizontal padding `0`
  (`setPadding(0, …)` lines 1548/1555). That is the clipped
  "Pairi/Conne" screenshot. No layout assertion exists anywhere.
- **Colors/label/version**: overlay bg is `0xFF0C0C0C` (not pure
  black), launcher label is `@string/application_name` (still the
  Termux-derived name), and no gate pins label text. Version gates
  exist but only as "increased vs baseline" + optional
  `--expect-version` the caller must remember to pass.

### RC3. Static script gates assert presence of strings, not behaviour
`run_tests.py` static section + gates group F are substring checks
(`"web_pair_publish || return 1" in inside_text`, index-ordering of
two substrings, etc.). They prove the *text* of the happy path exists.
They cannot catch: pair published but code already consumed, ready
published for a server that died 1s later, stale `web-ready` from a
previous boot, watchdog parked in monitor loop while Java waits
forever for a fresh pair. Ordering-by-`str.index` also silently
passes if a second, wrong call site is added earlier/later.

### RC4. `--strict-assets` covers scripts, not dex
Gates verify `assets/run.sh|inside.sh == source tree`, but for Java
there is no source↔dex equivalence check beyond R-ids/class names.
A stale `classes7.dex` (Java edited, dex not rebuilt, or vice versa)
ships green. v2.4.1/v2.5.0 both changed Java behaviour; the suite
would not notice if the APK contained the previous overlay logic.
Fix: dex string-pool scan for the contract strings (§5, gate H2).

### RC5. Cleartext gate lives only in `verify_apk.py`
`usesCleartextTraffic=true` is checked in `verify_apk.py:415-424`
and asserted in `build_v222.py:544`, but **not** in
`test_v222_gates.py`. Anyone running the gates file alone (the
documented release gate) can ship an APK whose WebView is blocked
from `http://127.0.0.1:4096` — exactly the v2.4.0 device error.
Every release-critical invariant must live in one gate entry point.

Also note: gates group G (`--sim`) adversarial cases are all
v2.2.2/v2.3.0-era (offline status, removed IP commands, dead tmux
pane). Not one web-launch failure case was added in v2.4.0, v2.4.1,
or v2.5.0 despite the launch mechanism changing completely twice.

## 3. NEW: real-binary integration test — `tests/real_binary_e2e.py`

The single highest-value addition. Runs the **official linux-x64
opencode binary** (same release line the phone installs; arch differs,
protocol identical) through the exact backend sequence, then redeems
the pair code over HTTP the way the WebView/SPA does. No Android, no
proot. Opt-in via env/flag because it needs network once; result must
be required for release (see §7).

### 3.1 Harness requirements

- Download: official release asset (`opencode-linux-x64.tar.gz` from
  the opencode GitHub releases, or the URL the official installer
  resolves). Cache under `tests/.cache/` (gitignored / excluded from
  source zip), keyed by version. Record `version` + `sha256` in the
  test output; if a pinned version is used, assert the hash. Prefer
  **latest** (that's what devices run) but print the version so a
  failure is attributable; support `OPENCODE_TEST_VERSION=x.y.z` pin
  for bisection.
- Sandbox: fresh `HOME` in `/tmp`, `XDG_*` redirected inside it,
  project dir = sandbox `opencodefiles/`. Free port: probe 4096,
  if busy pick a free port and pass it through — this requires
  `inside.sh` to honour `WEB_PORT`/`WEB_HOST` env overrides in
  v2.6.0 (testability hook; defaults unchanged 127.0.0.1:4096).
  If the integrator won't add the override, test must hard-fail with
  "port 4096 busy" rather than skip.
- Two layers, both required:
  - **L1 protocol**: drive the binary directly (`service set
    port/hostname/password`, `service start`, `pair`, HTTP redeem).
  - **L2 backend**: run the real `inside.sh` web watchdog against
    the real binary (stub only `apt-get/dpkg/tmux/getent/df` as in
    the sim; `curl` and `opencode` are REAL). Wait for `web-ready`,
    redeem the published pair code, then kill the service and assert
    recovery. This is the test that would have caught screenshot 2's
    backend half.
- Cleanup: `service stop` + kill process group in `finally`, even on
  failure; assert port free at end (no leaked daemon on the VM).
- Timeouts: every wait bounded (health ≤30s, recovery ≤45s), failure
  dumps last 100 lines of watchdog stdout + service log dir listing.

### 3.2 Exact checks (name → assertion)

L1 protocol:
1. `real: binary version runs` — `--version` exit 0, semver printed.
2. `real: service configure` — `service set port/hostname/password`
   each exit 0; `service get` JSON contains the port + `127.0.0.1`.
3. `real: service start + health` — `GET /api/info` with basic auth
   `opencode:<pw>` → 200 within 30s.
4. `real: health rejects wrong password` — same request, wrong pw →
   401/403 (proves `web_health`'s auth is load-bearing; stub never
   tested this).
5. `real: root without auth is not the app` — `GET /` no auth →
   401 or body/redirect indicating connect; record actual behaviour
   and assert it is **not** 200-with-app. (Pins upstream contract.)
6. `real: SPA shell served` — `GET /` with basic auth → 200,
   `text/html`, contains root element + at least one JS asset URL.
7. `real: SPA bundle error-string contract` — fetch the JS bundle(s)
   referenced by the shell; assert each of `"No OpenCode server
   found"`, `"Couldn't load mobile navigation"`,
   `"Connect to a server"`, `"serve --service"` is present in the
   bundle **or** the test fails loudly listing which vanished.
   This is the upstream-drift alarm: if OpenCode rewords its error
   page, this test breaks before users see it, and the Java DOM
   list (§5 H1) gets updated in the same commit. (If a string is
   split/minified in the bundle, assert on the longest stable
   substring and document it in the test.)
8. `real: pair code issued` — `opencode pair` exit 0, output matches
   `/auth/connect/([A-Za-z0-9_-]{8,})` (same regex as
   `web_pair_publish`).
9. `real: pair redemption like browser` — fresh cookie jar,
   `GET /auth/connect/<CODE>` (follow redirects as a browser would)
   → success status and a `Set-Cookie` session cookie is stored.
10. `real: cookie-only API access` — with only the cookie jar (no
    basic auth), `GET /api/info` (or the session/project endpoint
    the SPA calls first — record which) → 200. This is the actual
    "paired" state the WebView needs.
11. `real: pair code is single-use` — second redemption of the same
    code with a fresh jar → non-success (401/403/404/410; assert
    not-2xx-with-cookie). Pins the consumed-code failure mode.
12. `real: invalid pair code rejected` — `GET /auth/connect/INVALID…`
    → non-success, no session cookie.
13. `real: service stop closes port` — after `service stop`,
    `/api/info` connection refused within 10s.

L2 backend (real `inside.sh` + real binary):
14. `real-backend: watchdog publishes pair+ready` — `web-pair-url`
    then `web-ready` appear (pair mtime ≤ ready mtime), pair file
    mode 600, ready contains `auth=pair` (+ v2.6.0 gen/boot lines).
15. `real-backend: published pair redeems` — extract code from
    `web-pair-url` `#pair=` fragment, redeem per check 9–10 with a
    fresh jar → cookie-only API 200. **This is the screenshot-2
    regression test.**
16. `real-backend: secrets not in logs` — password and pair code
    absent from watchdog stdout/stderr, `backend.log`, `web.log`.
17. `real-backend: server death detected + healed` — kill the
    service process (not the watchdog); assert `web-ready` removed
    within ~15s, then republished with a **new** pair code (different
    from check 14's, gen incremented if present) within 45s, and
    the new code redeems (fresh jar, cookie-only 200).
18. `real-backend: reopen/reattach republishes pair` — with server
    healthy and first code consumed, trigger the v2.6.0 reattach
    path (second launch / `web-repair-request action=republish-pair`
    per audit 09 §4.3); assert a fresh pair file (new mtime + new
    code) within 15s and it redeems. Directly encodes audit 09 F1.
19. `real-backend: clean shutdown` — TERM watchdog → `web-ready` and
    `web-pair-url` removed, no orphan service on the port.

## 4. NEW failure simulations — extend `tests/e2e_install_sim.py`

Keep cases 1–5 untouched (♻). The stub binary/curl gain **fault
knobs** (marker files in `$STATE`, same pattern as `sim-slow-tools`):
`sim-health-fail-after=N` (curl `/api/info` succeeds N times then
exit 7), `sim-health-flap=N` (fail N probes then succeed),
`sim-pair-mode=ok|garbage|fail|consumed`, `sim-spa-500` (curl `/`
fails while `/api/info` succeeds — requires `web_health` tiers to
probe `/`; if v2.6.0 health stays info-only, this case asserts the
degraded reason is published instead), `sim-service-start-rc=1`.
Crucially, remove the stub's watchdog-killing side effect for the new
cases: `service start` must NOT kill `$PPID`; the case harness owns
watchdog lifecycle (start in background, poll state files, TERM at
end, assert exit). Cases 1/4 keep the old capture-and-kill behaviour
via a `sim-kill-watchdog` marker so existing counts don't change.

New cases (each: exact name → assertion):

6. **Server dies after ready** (`case_server_death`):
   - `6. ready published, then server death removes web-ready ≤15s`
   - `6. watchdog restarts service + publishes FRESH pair (code differs, mtime newer)`
   - `6. restart count/backoff recorded (web-state reason/gen)` (v2.6.0 fields)
7. **Pair invalid** (`case_pair_invalid`, `sim-pair-mode=garbage`
   then `fail`):
   - `7. garbage pair output never published as web-pair-url`
   - `7. web-ready not published without valid pair (no auth=pair lie)`
   - `7. pair failure retries bounded, then fallback/degraded reason published`
     (assert fallback `?password=` URL or `reason=pair-failed`, per
     v2.6.0 design — not an infinite silent loop; count `pair` calls
     ≤ bound)
8. **Health flaps** (`case_health_flap`, fail 1 probe, then 2, then ok):
   - `8. single health failure does not restart service (service start count unchanged)`
   - `8. flap does not republish pair (pair mtime/code unchanged)`
   - `8. sustained failure (≥3 probes) does restart` (hysteresis both ways)
9. **Stale web-ready** (`case_stale_ready`): pre-plant `web-ready` +
   `web-pair-url` with old boot/gen (v2.6.0) or old mtime + dead
   server before launch:
   - `9. stale ready/pair deleted before any new publish`
   - `9. Java-visible state never points at dead server (ready absent until health ok)`
   - `9. ready without pair (or pair without ready) is repaired, not trusted`
10. **Repair-request** (`case_repair_request`, audit 09 §4.3):
    - `10. web-repair-request action=republish-pair ⇒ fresh pair + ack with matching nonce ≤15s`
    - `10. action=restart ⇒ service stop+start, gen increments, ack ok`
    - `10. malformed/unknown action ⇒ ack error, watchdog alive, no restart loop`
    - `10. request file consumed (deleted) exactly once`
11. **Consumed pair + reopen healthy** (`case_reopen_consumed`, audit 09 F1):
    server healthy, pair already redeemed (stub `sim-pair-mode=consumed`
    for the old code), relaunch:
    - `11. reopen with healthy server publishes fresh pair link`
    - `11. fresh code differs from consumed code`
12. **Circuit breaker** (`case_circuit_breaker`): server dies
    immediately after every start:
    - `12. >5 restarts/10min ⇒ circuit opens, reason=circuit-open published`
    - `12. circuit-open still probes slowly (no hot loop: start count bounded over 20s)`
    - `12. repair-request closes circuit and retries`
13. **Second watchdog** (`case_double_watchdog`): launch watchdog twice:
    - `13. exactly one pair publisher (second exits 0 / attaches)`
    - `13. pair file written by one pid only (no interleaved codes)`

Sim updates for the new launch mode generally: wherever v2.6.0
changes the contract (gen/boot lines in `web-ready`, `web-state`
file, repair ack), update case 1/4 assertions to the new fields
**and** keep asserting the old first-line formats (`web-url` =
`http://127.0.0.1:4096`, pair URL shape, 600 modes, vault
exclusions ♻) so the Java contract can't drift silently. Add
`web-repair-request`/`web-repair-ack`/`web-state`/`web.log` to the
vault-exclusion assertion in case 1 (runtime state must not be
snapshotted/restored stale).

## 5. NEW static gates — `tests/test_v222_gates.py` groups H + I

Group H reads `TermuxActivity.java` source **and** the candidate
APK's dex string pools (reuse `parse_dex` string extraction; scan
all dex, or classes7+classes8 at minimum). Group I extends
manifest/APK assertions. All must FAIL on v2.5.0 unless marked ♻.

### H. Java/WebView contract
- H1 `java: DOM error strings complete` — source contains each of
  `"No OpenCode server found"`, `"Couldn't load mobile navigation"`
  (accept `Couldn\u2019t`/escaped form — normalize unicode escapes
  before matching), `"Connect to a server"`, `"serve --service"`,
  and the connect-check treats **any** of them as not-ready
  (assert they occur inside the `evaluateJavascript` script or a
  constant it references, not merely in a comment: strip `//` and
  `/* */` comments before searching).
- H2 `dex: DOM error strings shipped` — same four strings present
  in dex string pool (catches stale dex, RC4). ♻-style: must pass
  on the v2.6.0 candidate, fails on v2.5.0 APK.
- H3 `java: overlay never fails open on unknown text` — the
  confirm path requires a positive app marker or the error-string
  check to have run; assert the old fail-open patterns are gone:
  no `attempt >= 8 … onWebPageConfirmed` unconditional confirm and
  no `contains("ok")` ⇒ confirm without error-string check in the
  same script. (Exact regex to be written against final v2.6.0
  code; intent: unknown/error DOM ⇒ stay behind overlay +
  repair-request, never reveal.)
- H4 `java: connect page triggers repair-request` — source writes
  `web-repair-request` (with `action=republish-pair`) from the
  connect/error path, rate-limited (assert a timestamp/cooldown
  field exists). Ties Java to audit 09 §4.3.
- H5 `java: loading layout cannot clip` — in the loading-overlay
  construction: loading container width `MATCH_PARENT` (not
  `WRAP_CONTENT`), horizontal padding ≥24dp on container or text
  views (`setPadding(` with non-zero left/right derived from
  density), both TextViews `MATCH_PARENT` width LayoutParams,
  `Gravity.CENTER` retained, no `setSingleLine(true)` /
  `setEllipsize` on loading texts. Assert `WRAP_CONTENT,
  ViewGroup.LayoutParams.WRAP_CONTENT` no longer used for the
  loading box.
- H6 `java: pure-black loading theme` — overlay + WebView +
  loading backgrounds `0xFF000000`; assert `0xFF0C0C0C` absent from
  the web-overlay code region. (If installer terminal also goes
  pure black per audit 04, assert `#000000` in the relevant
  colors/OSC strings in run.sh too.)
- H7 `java: loading animation present` — animated indicator beyond
  stock spinner per v2.6.0 design (e.g. `ObjectAnimator`/
  `ValueAnimator`/custom draw/`postDelayed` text cycle) exists in
  loading code, and is stopped when overlay hides (assert a
  cancel/removeCallbacks call). Prevents "animation" regressing to
  static text or leaking a runnable.
- H8 `java: loading font applied` — if a font asset is bundled:
  asset exists in APK (`assets/fonts/…`), `Typeface.createFromAsset`
  (or `ResourcesCompat.getFont`) referenced, applied to both
  loading TextViews. If system font is chosen instead, gate asserts
  the chosen family name string. Either way it can't silently drop.
- H9 `java: no terminal button in web mode` ♻ — no
  terminal/web toggle identifiers (`ToggleTerminal`, `mWebToggle`,
  floating button) in source or dex strings; extra-keys toolbar
  hidden in web mode (`getTerminalToolbarViewPager` + `GONE` in
  `showWebOverlay`) still present.
- H10 `java: pair load once per mtime + overlay until verified` ♻ —
  `mWebPairAttemptedMtime`, `pairedPairMtime`, generation guard
  (`mWebCheckGeneration`) still present (mechanism preserved).

### I. Manifest / identity / secrets
- I1 `manifest: versionCode 2600 / versionName 2.6.0` — exact, not
  just increased; plus `APP_VERSION="2.6.0"` in run.sh assets ♻
  (extends existing APP_VERSION gate). Make `--expect-version`
  default to the version in `build_v222.py` so it can't be forgotten.
- I2 `manifest: label OpenCode` — application label resolves to
  exactly `OpenCode`: parse manifest `label` attr → if `@string/…`
  ref, resolve via arsc string value (extend arsc parser to return
  string values for `string` type, or shell out to
  `aapt2 dump badging` from toolchain and assert
  `application-label:'OpenCode'`). Also assert no remaining
  `OpenCode CLI`/`Termux` launcher label in badging output.
  Package stays `com.termux` ♻ (install-over).
- I3 `manifest: usesCleartextTraffic=true` — move/dupe from
  `verify_apk.py` into gates (RC5): application element attr true.
- I4 `manifest: debuggable=false` ♻-assert (currently only build
  script asserts; gate it).
- I5 `cert: identical to baseline` ♻ already gate E — keep, and
  also assert equals pinned `EXPECT_CERT_SHA256` from
  `verify_apk.py` so baseline mix-ups can't pass.
- I6 `R-ids resolve` ♻ already gate D (14,309 values) — keep;
  print count in summary so a drop is visible.
- I7 `secrets: no credential material in APK` — scan assets +
  dex strings + zip entry names for: `web-password` file entry,
  `#pair=` followed by ≥8 token chars (real code baked in),
  `?password=` with non-placeholder value, `sk-…`/`ghp_…`/private
  key headers, the sim code `SIMPAIRCODE123456`. Allowlist:
  format strings (`#pair=%s`, `?password=%s`).
- I8 `assets: runtime state files not bundled` — no
  `web-ready`/`web-pair-url`/`web-repair-*`/`installed` entries in
  APK zip.
- I9 `dex changes within whitelist` ♻ gate E — keep
  classes7(+classes8) only; if v2.6.0 Java needs a new dex,
  update whitelist deliberately in the same commit, never silently.

### `run_tests.py` additions (unit/static, fast)
- `version 2.6.0 in run.sh` (update existing 2.5.0 check).
- `web-state/gen/boot published` + `repair-request handled` +
  `health hysteresis (3 fails)` + `circuit breaker` substring/unit
  checks mirroring §4 (extract pure functions where possible:
  e.g. unit-test the restart-budget counter and health-tier
  classifier by extraction, like existing config/lock units).
- `web.log exists, secrets redacted` — grep that service/pair calls
  no longer discard stderr to `/dev/null` without logging
  (audit 09 §7 gate), and pair code/password never reach `web.log`
  (sim case 1 extension).
- `opencode-web command` help/status assertions if added (audit 09
  §4.5): help lists it, status reads web-state truthfully.

## 6. Mutation check — prove the new gates bite

Before shipping, integrator runs the new gates/sim against the
**v2.5.0 APK + v2.5.0 source** (git stash / `backups-v250/`) and
records expected failures: H1, H2, H3, H4, H5, H6, I1, I2 fail;
sim cases 6–13 fail (or error on missing knobs — acceptable if
documented); real-binary L2 check 18 fails (no republish on
reattach). If any of these pass on v2.5.0, the gate is wrong.
Keep this as a one-time recorded run in the release notes, not a
permanent test.

## 7. Release gate command set (v2.6.0)

```bash
python3 tests/run_tests.py
python3 tests/e2e_install_sim.py            # cases 1–13
python3 tests/real_binary_e2e.py            # L1+L2, latest binary
python3 tests/test_v222_gates.py dist/OpenCode-CLI-v2.6.0-arm64.apk \
    --expect-version 2.6.0 --strict-assets --sim --allow-classes8
python3 verify_apk.py dist/OpenCode-CLI-v2.6.0-arm64.apk 2.6.0 \
    --base ~/workspace/your_files/OpenCode-CLI-v2.5.0-arm64.apk --allow-classes8
```

Expected counts (integrator updates to actuals, must be ≥):
run_tests ≥78, sim ≥58 (40 + ~18 new), gates ≥95 (80 + H/I ~15),
real-binary 19/19. Any count *decrease* vs v2.5.0 in the old groups
is a release blocker. `real_binary_e2e.py` may be skipped only with
an explicit recorded reason (e.g. upstream release outage) — never
silently, and never for the build that ships to Arsham's phone.

## 8. What not to change

Installer daemon/viewer sim cases 1–3, vault snapshot assertions,
R-id/arsc/baseline gates A–F, lock/config/tar unit tests, secret
pre-filter tests — all ♻ preserve exactly. New tests add layers;
they don't replace the packaging gates that caught v2.2.1.
