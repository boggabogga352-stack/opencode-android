# Audit 06 — Verification gaps + adversarial launch simulation (v2.2.2)

Scope: `tests/run_tests.py` (45 tests), `run.sh` (2179 lines), `inside.sh` (539 lines),
APKs v2.1.0 (works) vs v2.2.1 (won't open). Method: read both scripts end-to-end,
ran the existing suite, ran ~70 adversarial sandbox launches with stubbed
`pkg/apt-get/proot-distro/tor/curl/tmux/git/df/sleep` (fresh install, upgrade,
offline, Tor dead/slow, half Debian, corrupt config/markers/locks, missing tools,
disk-full via `df` stub, vault-not-a-directory, unwritable HOME, `env -i`, typo
modes), static checks in Python (shellcheck not installed), and built a new
pure-stdlib APK gate suite. No project source or existing tests were modified.

Deliverable: `tests/test_v222_gates.py` (672 lines, stdlib only, no SDK/device).

## 0. Verdict

The 45/45 green suite proved almost nothing about the shipped artifact: it never
opens the APK, never executes `inside.sh`, never runs `auto`/`run` (the actual
launch), and its sandbox modes are exactly the modes dispatched before the
network gate. Every "won't open / closes fast / hangs" class below was reproduced
in simulation. The new gate suite catches the v2.2.1 killer three independent
ways and passes v2.1.0 clean:

| Gate run | Result |
|---|---|
| `test_v222_gates.py OpenCode-CLI-v2.1.0-arm64.apk` | **32 passed, 0 failed**, 5 warn, exit 0 (0.9s) |
| `test_v222_gates.py OpenCode-CLI-v2.2.1-arm64.apk` (baseline v2.1.0 auto) | **38 passed, 7 FAILED**, exit 1 |
| same + `--sim` on v2.1.0 APK (simulates current source) | 9 additional FAILs = the v2.2.2 script fix list |

v2.2.1 gate failures: (1) `res/raw/bell.ogg` deflated; (2) arsc type indexes
shifted (anim min 0x2c, attr min 0x4dc, id min 0x1fc, … 17/18 types);
(3) **14,377/14,377 R constants mismatch** (all in `classes3.dex`, e.g.
`Landroidx/appcompat/R$anim;.abc_fade_in=0x7f010000 MISSING in arsc`);
(4) 5,414 baseline resources moved id; (5) 576 `res/*.xml` changed (relink
signature); (6) proxy.env validator rejects generated proxy.env;
(7) `remain-on-exit` without dead-pane recovery.
Passing on both (so they are not the cause): alignment, arsc stored, manifest
refs resolve (manifest was relinked too), components exist, cert identical
(`b6da0148…`, matches apksigner), package/versionCode, native libs unchanged,
only `classes7.dex` changed, assets byte-equal to source tree in v2.2.1.

Note on the brief: R classes live only in `classes3.dex` (14,377 values);
the other 15 dex carry inlined constants, which is why the R-vs-arsc check is
the right proxy and why a future R8 build that strips R classes would need the
baseline id-stability gate (E) as backstop — it is already in the suite.

## 1. What run_tests.py actually proves vs claims

Ran it: 45 passed, 0 failed, 5.3s. Breakdown of the 45: syntax 2, extracted-unit
15, lock race 1, sandbox modes 8, git auto-commit 8, JSONC 2, static grep 8,
no-pwned 1.

| Test | Claims | Actually proves | Blind spot |
|---|---|---|---|
| `bash -n` ×2 (L46) | scripts valid | parseable | no execution, no `set -u` runtime, no shellcheck |
| unit extract (L50-96) | config/lock/tar/ip safe | those 10 functions in isolation, hand-fed `STATE`/`CONFIG_KEYS` | functions extracted by regex `^name\(\) \{.*?^\}` — silently tests a copy, not the wired program; `load_config` itself never run; huge/future values untested |
| lock race (L99) | 1 winner of 20 | mkdir lock under `sleep 2` | stale/foreign/future-mtime locks, PID reuse, lock at launch (the user-visible one) untested |
| sandbox modes (L112-130) | modes work | help/config/disk/verify/search-history with **all stubs exit 0**, no Debian, no marker | these are precisely the modes dispatched *before* `ensure_termux_packages`; status/backup/vault/my-ip/version/auto/run/shell/update/tools/snapshot/doctor/clean/new-ip/ip-*/restore/import never run; exit codes mostly unchecked; `verify` passes on "system snapshot" substring even when none exists |
| git secret filter (L133-167) | secrets never committed | good test: nested .env/credentials/id_rsa/token/huge excluded, `.env.example` kept | root-only `.env.example`; no symlink/`.gitmodules`/renamed-secret cases |
| JSONC (L170-182) | inside.sh protects JSONC | **nothing about shipped code** — reimplements the regex in Python and tests the copy; only greps `jsonc_ok()` exists | drift-proof failure: shipped `jsonc_ok` can break and this stays green |
| static gates (L185-193) | no curl\|bash, features present | substring presence | L186 precedence makes the curl\|bash check near-vacuous; L187 hardcodes `APP_VERSION="2.2.1"` so the suite **must** fail on the v2.2.2 bump (or tempt a blind edit); grep for `last-newnym` proves a string exists, not the clamp that is missing (§3 F-06) |
| — | APK opens | **APK never opened**: no arsc/dex/manifest/cert/alignment/asset-vs-source check | the exact v2.2.1 failure class |
| — | inside.sh works | never executed (only `bash -n` + grep) | tmux/Tor-proxy/tools/version-probe bugs (§3) all invisible |
| — | launch works | `auto`/`run` never simulated | lock-block, retry-double-launch, Tor delay, first-install all invisible |
| — | failure handling | no offline/failure stub anywhere (every stub `exit 0`) | dispatch-order bug (§3 F-03) invisible |

Also: tmp dir is deleted at the end (no failure evidence kept), no timeouts on
mode runs that could hang in real life (`bash()` default 60s would mask a
90s `ensure_storage` wait as a test error, not a finding), no stderr assertions
(unbound-variable noise would pass), no `env -i` run.

## 2. Simulation matrix (summary of ~70 runs)

Stubbed PATH, fast `sleep` (0.02s) except where noted; real-sleep timing is
computed from the code in §4. "rc" is process exit; in Termux, nonzero/exit =
session closes = "won't open" from the user's seat.

| Scenario | Result |
|---|---|
| Upgrade, marker+Debian ok, Tor dead | rc 0, direct fallback, login once — OK |
| Login exits 1 / 42 | **login invoked 2×** (retry), rc preserved |
| Login exits 126 / 127 | login 1×, rc preserved (no retry where it could help) |
| Login hangs (proot stub sleep 30) | **hangs forever**, no timeout anywhere on login path |
| Fresh install, offline, tools missing, disk ok | rc 1 after apt retry×3, installer UI failure screen — resumable, OK-ish |
| Fresh, Debian download fails | rc 1; LXC index curl fail ⇒ sources 2–4 skipped entirely, falls to `retry proot-distro install debian` ×3 |
| Fresh, proot rc 0 but no rootfs appears | rc 1 (debian_ok gate works) |
| Half Debian + installed marker | rootfs kept (good), login attempted, rc 1 |
| Half Debian, no marker | rootfs `rm -rf`'d, download chain, rc 1 |
| Vault restore ok but `login version` fails | **"Setup complete" + rc 0 path, marker never set** ⇒ next launch restores vault again over home; exit path spawns background snapshot of the broken system |
| Offline + proot/tor/curl missing: help/disk/verify/config/clean/logs/search | rc 0 |
| Same: **status/backup/vault/my-ip/version/new-ip/ip-check** | **rc 1** (doctor dump), never reach their own code |
| Same: doctor | rc 0 (but see network/vault-verify cost, F-11) |
| help, Debian present, marker missing | rc 0 but **logs into Debian** (`login … inside.sh version`) |
| help, proot hangs, marker missing | **help hangs forever** |
| Corrupt config ×5 (garbage/dup/empty/bad country) | rc 0, restored — good |
| Config `IP_RENEW_SECONDS=999999999999999999999` | `[: integer expression expected` on stderr, value survives sanitizer |
| Future `last-newnym` (+86400) | **`sleep 86411` twice** in new-ip (stubbed; real = 24h hang) |
| Launch lock held by `exec -a 'bash /some/other/run.sh'` sleeper | rc 0, "already running", session closes — **blocked by foreign process** |
| Launch lock, empty pid, fresh mtime | blocked same way (age ≤5s grace) |
| Launch lock, empty pid, **future mtime** | blocked; stays blocked until mtime+5s real time |
| HOME unwritable (`/proc/...`) | rc 0 (!), mkdir/config errors, misleading "already running" path |
| Vault path is a file: snapshot | rc 1 after full 45×2s storage wait (90s real) |
| Vault path is a file: auto | rc 0, continues without vault — good |
| Disk full (`df` stub 1MB free), fresh | rc 1 preflight with clear message — good |
| Disk full, installed | rc 0, launches — good |
| Typo mode `stats` | silently becomes `run`, launches OpenCode with arg `stats` |
| `env -i` help/auto | rc 0 — `set -u` clean on these paths |
| Arg edges: config get/set/bogus, restore/import/search no-arg | rc 1 with usage — good; `ip-renew bogus` rc 0 shows status |
| Tor pidfile appears after 3s (real sleep) | **declared failed in 0.3s, tor-data wiped, retried, failed again** |
| inside: dead tmux pane (has-session ok, attach = corpse) | rc 0, **OpenCode never runs**, every reopen same |
| inside: tmux new/attach fails | rc 1, **no fallback** to direct exec |
| inside: `version`, tools missing, apt fails | rc 1, apt update ×3 — version is not a probe |
| inside: broken binary, offline | rc 1 after installer curl ×3 |
| inside: update lock held + broken binary | 151 sleeps = **300s wait**, then rc 1 |
| inside: unknown mode | treated as `run` (tmux path) |
| inside: empty proxy.env | validation passes, then TCP check saves it ("direct") |

## 3. Findings (severity, location, reproduction, exact fix)

Cross-refs: proxy validator and dead-pane also in audits 03/01; independently
reproduced here and now encoded as gates F/G.

### F-01 CRITICAL — No APK-level gate existed (process root cause)
`tests/run_tests.py` whole file. Repro: v2.2.1 is 45/45 green and unopenable.
Fix: ship `tests/test_v222_gates.py` as a hard release gate (see §5); never
deliver an APK that has not passed it against the last known-good baseline.

### F-02 CRITICAL — Dead tmux pane trap: reopening never relaunches OpenCode
`inside.sh:526-534`: `remain-on-exit on` (global) + `has-session` ⇒ attach.
After OpenCode exits/crashes, the dead pane persists; every reopen attaches to
"OpenCode exited with code N. Press Enter to close." Sim: rc 0, opencode binary
never invoked. Fix: before attach, check
`tmux list-panes -t opencodefiles -F '#{pane_dead}'`; if dead,
`tmux respawn-pane -k -t opencodefiles "<same command>"` or kill-session +
new-session. Set `remain-on-exit` per-pane/session after creation, not `-g`
before. Also `exec tmux attach` failure (L534) must fall back to
`exec "$HOME/.opencode/bin/opencode" "$@"` instead of closing the session.

### F-03 HIGH — Dispatch order: read-only commands require network/tools
`run.sh:2039` `ensure_termux_packages` gate sits before status (2058),
backup (2062), export, vault, my-ip (2052), ip-check, new-ip, and the final
case (version/shell/tools/update). Sim: offline + missing proot/tor/curl ⇒
status/backup/vault/my-ip/version/new-ip/ip-check all rc 1 with doctor dump.
`opencode-status` is documented "cached, fast" (help L1610) and is neither.
Fix: move status/backup/export/vault/my-ip/ip-history/logs/help/disk/verify/
config/search-history/clean dispatch above `ensure_termux_packages`;
only auto/run/direct/update/shell/tools/new-ip/ip-check need packages.
`version` should not need Debian download either (see F-05).

### F-04 HIGH — Self-heal probe runs for every mode and can hang/install
`run.sh:1983`: `!installed && debian_ok && login_debian version` runs before
help/disk/verify/config dispatch, with **no timeout**. Sim: `help` logs into
Debian; with hanging proot, `help` hangs forever. Worse, inside `version`
(F-05) can apt-install and network-update. Fix: restrict probe to
auto/run/direct; wrap `timeout 20`; make inside `version` read-only first.

### F-05 HIGH — inside.sh `version` is not a probe
`inside.sh:450` `ensure_tools` before the mode case; `version` (461) calls
`ensure_opencode 0` (network latest-check + possible install). Sim: tools
missing + apt fail ⇒ `version` rc 1 after apt×3. Every host-side health check
(`run.sh:710,728,1908,1923,1983,2165`) inherits install/hang behaviour.
Fix: dispatch `version` before `ensure_tools`; version = print
`installed_version` (cached, `timeout 10` already there) and exit; never
install/update on a probe. Same for a new `inside.sh ping` if needed.

### F-06 HIGH — Unclamped time arithmetic: future timestamps hang launch for a day
`run.sh:1062-1064`: `wait_s=$((11-(now-last))); sleep "$wait_s"` — future or
corrupt-huge `last-newnym` ⇒ `sleep 86411` (sim-proven, twice per new-ip).
Same pattern class: lock mtime in future ⇒ empty-pid lock unstealable
(`run.sh:82-88`, sim-proven); `latest-version-cache`, `tools-topup-attempt`,
`last-apt-upgrade`, `vault-snapshot-attempt` future ⇒ feature silently never
runs again; config `IP_RENEW_SECONDS=999…(21 digits)` passes `is_uint`,
breaks `[ -lt ]` (stderr noise, value kept, daemon sleep huge).
Fix: clamp every `now-last` to `[0, cap]`; reject config numerics with
length >10 digits in `load_config` sanitizer; treat future mtime as stale.

### F-07 HIGH — Launch lock identity is a substring; foreign/stale lock closes the app
`run.sh:209-213` + `pid_is` substring match on `"run.sh"` (L54-65). Sim: an
unrelated process with cmdline `bash /some/other/run.sh` blocks launch with
rc 0 + sleep 4 + close — indistinguishable from "won't open". PID recycling
makes this a when, not if, on Android. Empty-pid lock also blocks.
Fix: match full path `"$HOME/.opencode-apk/run.sh"` **and** mode `auto`;
store `pid + starttime` (`/proc/<pid>/stat` field 22) in lock and verify both;
on contention, print owner pid/cmdline and offer steal instructions instead
of silently closing; consider attaching to existing tmux session instead of
exiting (that is what the user actually wants on reopen).

### F-08 HIGH — login retry relaunches OpenCode on any exit <126
`run.sh:1953-1960`: rc 1/42 ⇒ whole `login_debian` again (sim: 2 logins).
User quits with error / config error ⇒ double launch, double Tor/IP work,
second attach to dead pane (F-02). rc 126/127 (the proot-missing case a fresh
probe could fix) is *not* retried. Fix: retry only when the failure is
provably pre-OpenCode (e.g. inside.sh writes a `login-ok` marker / distinct
exit code 125 for capability failure); never retry `run`/`shell` after
OpenCode started.

### F-09 HIGH — First-install/vault-restore success is declared without verification
`run.sh:692-741`: vault-restore path returns 0 even if `login version` fails
(marker unset); fresh path likewise. Sim: "Setup complete", proceeds to launch,
fails, marker still unset ⇒ **next launch re-restores the vault over the home
directory**, and the auto-exit path (`vault_auto_snapshot_if_due`, L2174)
spawns a background snapshot that can overwrite the good vault with the broken
system. Fix: `first_install_ui` returns nonzero if marker not set; main then
exits with resume message (existing L1988 path). Never auto-snapshot when
`installed` marker is absent.

### F-10 MEDIUM — Tor start race + worst-case launch delay is minutes
`run.sh:1014-1026`: `tor_running || return 1` on first loop iteration — if the
pidfile lands after ~0s, Tor is declared dead, `start_tor_fresh` wipes
`tor-data` (guards lost) and retries into the same race. Sim (pidfile at 3s):
failed twice in 0.3s. Fix: grace period — only fail on `tor_running` after
≥10s, or check pidfile existence separately from identity.
Delay budget (real sleep, Tor dead/offline): `start_tor_once` 45×2=90s ×2
(fresh-data retry) = 180s, then exit_ip 3×12s, geo 10s, latency 15s, rotation
loop deadline 75s checked only *after* geo+latency so it overshoots;
`ensure_storage` 90s; update-lock wait 300s (inside L360); checkpoint 20s.
A "won't open" report can be a 3–5 minute silent wait. Fix: global launch
deadline for Tor (e.g. 45s total, then direct with warning), progress output
every 10s, `timeout` on every network call (most have it; login/proot does not).

### F-11 MEDIUM — doctor/status are slow and doctor mutates
`doctor` (`run.sh:1158`): `fix_mirror` rewrites `sources.list` before printing;
`direct_ip`+`exit_ip` up to ~52s offline; `vault_verify_cached` full
gzip+sha256 over multi-GB on cache miss. `status_cmd` does `du -sh` + git
status on the whole project. `ip_check` calls `direct_ip` twice.
Fix: doctor read-only by default (`--fix` to mutate), cache IPs with age,
skip vault verify unless asked, `timeout` wrappers.

### F-12 MEDIUM — Exit codes lie
rc 0 on: lock-blocked launch (213), HOME-unwritable launch, doctor/status/
vault/my-ip/new-ip/ip-check/logs regardless of failure, `ip-renew bogus`.
Automation (and the Java side) cannot distinguish success from failure.
Fix: nonzero on failure paths; keep 0 only for real success / user quit.

### F-13 MEDIUM — Unknown mode silently launches OpenCode
`run.sh:195` `*) MODE="run"` and `inside.sh:499` `run|*)`. Sim: `stats` typo
launches OpenCode with arg `stats`. Intentional for `oc <args>` passthrough,
but a typo'd backend command should not start a Tor rotation + session.
Fix: keep passthrough only for args starting with `-` or known OpenCode
subcommands; otherwise usage + rc 1. At minimum log/print what happened.

### F-14 LOW — Static-check findings (Python-implemented; shellcheck absent)
- `bash -n` clean both scripts. No `local`/`return` outside functions
  (nested `jsonc_ok`/`install_once` definitions are legal but global after
  first call — `inside.sh:190,325`).
- `rm -rf` targets are all quoted and prefixed (`$STATE/`, `$PREFIX/…`,
  `$HOME/.cache/*`) — but if `HOME=/` or `OPENCODE_VAULT=/` via env, clean/
  snapshot become destructive; add sanity refusal for `/`, empty, relative.
- Word-splitting: `prune_old_backups` L1270 `for f in $(ls -t …)` and
  `rotate_logs_inner` L1825 — breaks on spaces; fixed filenames today, still
  replace with `find -print0`/glob+sort.
- Unguarded `$1` in helpers (`valid_ipv4`, `atomic_echo`, `lock_*`): under
  `set -u`, a no-arg call kills the (sub)shell — verified. Add `${1:-}` guards.
- Empty-array `"${kernel_opt[@]}"` (L1949) is fine on bash ≥4.4 (Termux 5.x),
  would be unbound on old bash — note, don't fix.
- `log()` echoes to stdout: `launch mode=…` and warnings pollute command
  output (visible in `logs`/`search-history` sim output). Send log echo to
  stderr or gate by mode.
- Hardcoded `/sdcard/...` in backup/export/import (L1219,1247,1737) ignores
  `OPENCODE_VAULT`; backup fallback `mkdir -p "$dest_dir"` unchecked (L1221).
- `ensure_termux_packages` spawns background apt for optional git/tmux/xz on
  **every** launch while missing (L758) — no singleton, apt-lock contention,
  phantom-process bait. Add lock + failure backoff stamp like tools-topup.
- `repair_dpkg` (L262) runs `apt-get install -f` with no timeout whenever
  `dpkg --audit` is non-empty — i.e. potentially every launch, offline.
- `ui_enter` trap (L371) is cleared by `ui_leave` (L380) and `first_install_ui`
  calls `ui_done_cursor` before the stages run (L699) — Ctrl-C during install
  has no cleanup trap; alt-screen is exited immediately then dashboard
  redraws with `\033[H\033[J` on the normal screen. Verify intent.
- Checkpoint kill (L2101-2105) kills the subshell, not git/tar children;
  orphans can `mv` a stale vault archive over a newer sync. Use process-group
  kill or lock-checked publish.
- `project_auto_commit` deletes `.git/index.lock` older than 120s even if git
  is alive-but-slow (L1528); no commit lock vs checkpoint/exit concurrency.

### F-15 LOW — Test-suite hygiene
Hardcoded version assert (run_tests L187), vacuous curl|bash check (L186),
JSONC copy-test (L170), substring-only asserts, tmp evidence deleted.
Fix: derive expected version from manifest/APK, execute shipped `jsonc_ok`
by extraction, assert exit codes + stderr emptiness, keep tmp on failure.

## 4. Worst-case launch timeline (installed, Tor dead, offline)

`auto_repair_fast` (rotate_logs, du-free) → checkpoint ≤20s → `setup_new_ip`:
Tor start 90s + wipe + 90s → direct fallback → login (no timeout) →
inside: tools-topup background (ok) → update-lock wait ≤300s if contended →
ensure_opencode latest-check ≤12s → tmux attach. First install adds
`ensure_storage` ≤90s + apt retries (3×(timeout+5s)) + Debian chain
(120s Docker + LXC curl retries + 600s installs). None of this prints a
heartbeat in the non-UI path. Recommendation: one launch deadline budget
printed to the user ("Tor: waiting… 20s, will continue direct at 45s").

## 5. The v2.2.2 gate suite (`tests/test_v222_gates.py`)

Pure stdlib; parses zip, binary AXML, `resources.arsc`, dex (R fields +
class table), and the APK signing block itself — no SDK, no device, ~1s/APK.

- **A Structure**: duplicates, required entries, dex contiguity, stored-entry
  alignment (4B; `.so` 4096B), `res/raw` media stored, arsc stored.
- **B Manifest**: package/version/sdk/permissions; every component
  (alias→targetActivity) exists in dex; every `@0x7f…` ref resolves in arsc.
- **C arsc**: package id/name, config conflicts, **per-type index starts at 0**.
- **D Dex R**: all 14,377 R values resolve to same type+name (`.`→`_`
  normalized; styleable = existence only); duplicate classes across dex.
- **E Baseline diff** (default baseline v2.1.0): cert identical, package
  identical, versionCode increases, permissions not added, **every baseline
  resource keeps its exact id**, none deleted, removed-entry whitelist
  (signatures + launcher-icon files; `--allow-removed` to extend),
  `lib/*.so` unchanged, mass `res/*.xml` change = relink FAIL.
- **F Scripts in APK**: `bash -n` on assets, `set -u`/CRLF/shebang,
  `APP_VERSION` == manifest versionName, proxy-validator accepts the exact
  generated proxy.env, remain-on-exit ⇒ dead-pane handling present;
  `--strict-assets` requires assets == source tree (use for release builds).
- **G Simulation** (`--sim`): 9 adversarial checks encoding F-02…F-08
  (offline status/backup/vault, pure help, clamped NEWNYM sleep, single
  login on rc 1, foreign lock, dead-pane respawn, read-only inside version).
  Currently 9/9 FAIL on v2.2.1 source — that is the fix list, and v2.2.2
  must make them pass. Keep `--sim` in CI; it takes ~2s.

Release command:
```
python3 tests/run_tests.py
python3 tests/test_v222_gates.py ~/workspace/your_files/OpenCode-CLI-v2.2.2-arm64.apk \
    --baseline ~/workspace/your_files/OpenCode-CLI-v2.1.0-arm64.apk \
    --expect-version 2.2.2 --strict-assets --sim
```
All three must exit 0. Then, and only then, device smoke test (install-over
v2.1.0, cold open, reopen after OpenCode exit, airplane-mode open, fresh
install) — no static gate replaces one real launch on the S21 FE.

Known gate limitations: inlined dex constants are covered indirectly via R
fields + baseline id stability (if R classes are ever stripped, E still
catches a shift; a same-id resource *content* swap would not be caught);
cert extraction scans the v2 block for the X.509 DER (validated against
apksigner on both APKs; if signing scheme changes, gate E fails loudly with
`candidate=None` rather than passing silently); Java behaviour is out of
scope (audit 04).

## 6. Recommended fix order for v2.2.2

1. Packaging: rebuild/transplant without relink; gate E/D/C green vs v2.1.0.
2. F-02 dead pane + attach fallback; F-08 login retry; F-07 lock identity.
3. F-03 dispatch reorder; F-04/F-05 pure probes with timeouts.
4. F-06 clamp all time arithmetic; F-09 verified first-install; F-10 Tor grace + deadline.
5. F-11/F-12/F-13 polish; F-14/F-15 hygiene.
6. `--sim` green, then device smoke test, then deliver.
