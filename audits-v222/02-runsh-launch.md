# run.sh launch-path deep audit (v2.2.2 fix)

Scope: `termux-app/app/src/main/assets/opencode/run.sh` (2179 lines, current tree ==
v2.2.1 APK asset, byte-identical, verified by unzip+diff), compared against
v2.1.0 APK asset (1595 lines). Read-only audit; simulations run in `/tmp/audit222`
with stubbed `proot-distro/tor/curl/apt-get/sleep` and fake HOME/PREFIX.
`bash -n` passes. No CRLF. No shellcheck available on this box.
UI functions (`ui_*`, `run_ui`) must stay byte-identical: every patch below is
outside them or in their callers.

Legend: **[PROVEN]** = reproduced in simulation. **[RISK]** = code-reading, needs
device/state condition stated.

## Executive summary — why "won't open / closes fast" (script side)

1. Any corrupt state shape (`config.env` a directory, `~/.opencode-apk` a file)
   kills or wedges launch before any UI, with a misleading message. [PROVEN]
2. Existing install + damaged/moved Debian rootfs = permanent stuck loop;
   `opencode-repair` prints "Debian OK" and exits 0 without fixing it. [PROVEN]
3. Vault-restore / first-install can succeed visually but never set the
   `installed` marker, so **every** launch re-restores the old snapshot over the
   live system. [PROVEN]
4. Missing `tor`/`curl` (optional!) makes launch apt-dependent: offline it
   retries apt, runs doctor, exits 1, never opens Debian/OpenCode. Same gate
   blocks `status/backup/vault/my-ip`. [PROVEN]
5. Offline/slow-network launch hangs 1–3 minutes in Tor bootstrap/verification
   before OpenCode appears — indistinguishable from "won't open", invites
   force-close/signal-9. [PROVEN call counts; timing from constants]
6. v2.2 regression `login_debian_retry`: any nonzero OpenCode/shell exit
   **relaunches it once** — "won't close", double update/tools runs. [PROVEN]
7. Launch lock covers only `auto`; `oc`/`run`/`direct`/`repair` in a second
   session run a second concurrent installer/Tor restart. [RISK, code-clear]
8. No version/migration gate at all: `APP_VERSION` is never compared, markers
   from v2.1 suppress all re-setup forever on upgrade.

---

## CRITICAL

### C1. Corrupt config/state shape kills launch instantly (`set -u`) [PROVEN]
- Where: `run.sh:32` (`mkdir -p` unchecked), `138-142` `config_valid`,
  `144-153` `parse_config`, `154-187` `load_config` (called at 187, before MODE).
- Scenario A: `~/.opencode-apk/config.env` is a **directory** (bad restore,
  sync tool, user error). `config_valid`: `[ -s dir ]` true, `grep` on a dir
  prints nothing to stdout, so `! grep -Ev … | grep -q .` succeeds and the
  duplicate check is empty → returns **valid**. Then `parse_config`:
  `read: read error: 0: Is a directory` + `k: unbound variable` under `set -u`
  → whole script dies at line 187. User sees two cryptic lines, shell prompt,
  OpenCode never opens. Reproduced exactly.
- Scenario B: `~/.opencode-apk` itself is a regular file. Reproduced:
  mkdir/config errors, then `lock_acquire` fails (stat fails → age 0, pid empty)
  → prints **"OpenCode is already running in the first session"**, sleeps 4,
  `exit 0`. Completely wrong diagnosis, forever.
- Scenario C: `config.env` unreadable (chmod 000 / ACL): same `config_valid`
  false-valid path as A on device (root in sim masked it; logic identical:
  grep emits nothing → "valid" → parse redirect/read fails).
- Patch (backend only):
```bash
config_valid() {
  [ -f "$1" ] && [ -r "$1" ] && [ -s "$1" ] || return 1
  # …existing checks, but make grep failure invalid, not valid:
  local bad
  bad="$(tr -d '\r' < "$1" 2>/dev/null | grep -Ev '…existing…' )" || true
  [ -z "$bad" ] || return 1
  …
}
parse_config() {
  local k="" v=""
  [ -f "$1" ] && [ -r "$1" ] || return 1
  while IFS='=' read -r k v || [ -n "$k" ]; do …; k=""; v=""; done < "$1"
}
# and at top, after STATE/PROJECT defined (line 32):
if ! mkdir -p "$STATE" "$PROJECT" 2>/dev/null || [ ! -d "$STATE" ]; then
  echo "ERROR: $STATE is not a usable directory. Rename it and reopen."
  echo "Your project ~/opencodefiles and vault /sdcard/.opencode-cli are untouched."
  sleep 5; exit 1
fi
```
  Also in `load_config`, if `config.env` exists but is not a regular readable
  file, rename it aside (`mv config.env config.env.bad-$stamp`) before
  `write_default_config` — currently `atomic_write` onto a directory
  "succeeds" by moving the temp file **inside** it (see H6).

### C2. Installed marker + broken Debian = permanent no-open; repair lies [PROVEN]
- Where: `run.sh:783-797` `ensure_debian`, `1983-1995` dispatch,
  `1897-1930` `deep_repair`.
- Scenario: upgrade/existing install where `debian_ok` (772) goes false —
  rootfs partially deleted by a cleaner, `bin/bash` symlink target gone,
  `etc/debian_version` removed, proot-distro upgrade moved layout. Because
  `$STATE/installed` exists, `ensure_debian` logs "keeping it" and returns 0.
  `login_debian_retry` fails (twice), auto prints "OpenCode exited…", exit 1.
  Every launch identical. `first_install_ui` never runs (marker present).
  Reproduced with stubs: auto exit 1, no repair attempt.
- `opencode-repair` reproduced: prints `[3/7] Checking Debian… Debian OK`,
  reinstall-OpenCode fails, `WARNING… Repair complete`, **exit 0**
  (`deep_repair` last command is `echo`; dispatch `exit $?` at 1965).
  Repair can never fix the one state that bricks launch.
- Patch: distinguish "rootfs present but heuristic fails" from "rootfs gone";
  never delete blindly, but offer/repair path must act:
```bash
ensure_debian() {
  debian_ok && return 0
  if [ -f "$STATE/installed" ]; then
    # Was installed, now broken: quarantine marker so installer/repair can
    # rebuild, but keep rootfs for manual salvage. Do NOT rm the rootfs here.
    if [ "$MODE" = "repair" ] || [ "${OPENCODE_FORCE_REINSTALL:-0}" = "1" ]; then
      mv -f "$STATE/installed" "$STATE/installed.broken-$(date +%s)" 2>/dev/null || true
    else
      log "Debian rootfs broken; run opencode-repair to rebuild it."
      return 1   # caller prints actionable error instead of fake launch
    fi
  fi
  …existing partial-cleanup + download chain…
}
# deep_repair: track failures and return nonzero; if ! debian_ok after
# ensure_debian, rm marker + re-run ensure_debian once (download chain),
# and only touch installed when login version actually succeeds.
```

### C3. First-install/vault-restore success without marker → restore every launch [PROVEN]
- Where: `run.sh:692-742` `first_install_ui`, esp. 704-717 (vault path) and
  728-741 (fresh path); gate at 1986.
- Scenario: vault snapshot exists, restore + `debian_ok` pass, but
  `login_debian version` fails (inside.sh update check offline, broken
  opencode binary, proot option mismatch). Code still shows success screen,
  `return 0`, launch proceeds — but `installed`/`tools-installed` never
  touched. Next launch: marker missing + vault present → **full vault restore
  over the live `usr`+`home` again**, wiping everything changed since.
  Reproduced: two launches, two restores, marker still absent, exit 0 both.
  Fresh-install path same shape: full installer UI (packages→Debian→tools→
  OpenCode stages) repeats every launch if only the final version probe fails.
- Patch:
```bash
# vault path, after debian_ok + project restore:
if login_debian version >/dev/null 2>&1; then
  touch "$STATE/installed" "$STATE/tools-installed"
else
  # System is restored and Debian works; do not re-restore next launch.
  # Record degraded state; inside run-mode will repair OpenCode itself.
  touch "$STATE/installed"
  log "Vault restored; OpenCode version probe failed, will self-repair on open."
fi
# fresh path: same — if all stages succeeded, touch installed even if the
# version probe fails; log the probe failure. Only stage failure returns 1.
```

### C4. Optional tor/curl missing ⇒ apt failure is launch-fatal, even offline [PROVEN]
- Where: `run.sh:744-770` `ensure_termux_packages`, gate `2039-2043`.
- `setup_new_ip` already degrades gracefully without tor (1098-1101), and
  OpenCode inside Debian has its own curl. Yet if `tor` or `curl` binary is
  missing/corrupt, launch runs `retry apt-get update` (3 tries) and on failure
  exits 1 **before** `ensure_debian`/login. Reproduced: installed+Debian fine,
  tor removed, apt failing → auto exit 1, zero login calls; `status` mode also
  exit 1 after apt retries + doctor dump. Modes behind the gate: ip-check,
  ip-history, my-ip, status, backup, export, vault, snapshot, new-ip, and all
  launch modes. Read-only commands must never apt-install.
- Also no `timeout` on foreground apt (update/install/upgrade, `repair_dpkg`
  262-271): a hung mirror/dpkg lock hangs launch indefinitely (Acquire
  timeouts are per-connection, not total). `retry` triples it.
- Patch:
```bash
ensure_termux_packages() {
  fix_mirror; repair_dpkg
  # Only proot-distro is launch-critical.
  if ! command -v proot-distro >/dev/null 2>&1; then
    retry timeout 300 apt-get "${APT_OPTS[@]}" update || return 1
    retry timeout 300 apt-get "${APT_OPTS[@]}" install -y proot-distro curl ca-certificates xz-utils tar || return 1
  fi
  # tor/curl/xz/git/tmux: best-effort background top-up, never fatal.
  if ! command -v tor >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 \
     || ! command -v git >/dev/null 2>&1 || ! command -v tmux >/dev/null 2>&1 \
     || ! command -v xz >/dev/null 2>&1; then
    ( timeout 180 apt-get "${APT_OPTS[@]}" install -y tor curl git tmux xz-utils >/dev/null 2>&1 || true ) &
  fi
  …
}
# dispatch: move status/backup/export/vault/my-ip/ip-history ABOVE the
# ensure_termux_packages gate (with help/disk/verify/config/doctor/clean).
```

### C5. Offline Tor path hangs launch 1–3 minutes [PROVEN counts]
- Where: `976-1026` `start_tor_once` (45×`sleep 2`), `1028-1051`
  `start_tor_fresh` (wipe + second attempt), `1087-1156` `setup_new_ip`,
  `931-945` `exit_ip` (3×12s), `967-974` latency (15s).
- Tor not running + offline/filtered: bootstrap wait 90s, **tor-data wiped**,
  second 90s = ~180s before "continuing direct". Reproduced 2 tor starts.
  Wiping data also destroys entry guards, making the *next* online bootstrap
  slower — failure makes failure worse.
- Tor running + network dead: `new_identity` + sleep 3 + exit_ip 36s +
  latency 15s + rotate… deadline 75s (1111) is only checked *between* tries,
  so worst ≈110s. Reproduced call sequence with instant stubs.
- User sees banner + "Getting a new public IP…" for minutes → force-close →
  signal-9 → next launch repeats. This alone reads as "won't open".
- Patch: hard launch budget + remember recent failure:
```bash
setup_new_ip() {
  …
  # Recent Tor failure: don't re-block launch; daemon/watchdog retries later.
  local fail_at=0; [ -f "$STATE/tor-fail-at" ] && fail_at="$(cat "$STATE/tor-fail-at" 2>/dev/null || echo 0)"
  is_uint "$fail_at" || fail_at=0
  if [ $(( $(date +%s) - fail_at )) -lt 600 ] && ! tor_running; then
    echo "Tor failed recently; opening direct (ip-renew will retry Tor)."
    return 1
  fi
  …
  # start_tor_once: 45 -> 20 iterations (40s); start_tor_fresh: second
  # attempt only if first failed fast (bind/config), not on bootstrap
  # timeout; never rm -rf tor-data on a plain network timeout.
  # On final failure: atomic_echo "$(date +%s)" "$STATE/tor-fail-at"
  # exit_ip: --max-time 12 -> 6; skip latency probe when ip empty;
  # check deadline before geo/latency probes too.
}
```

### C6. v2.2 regression: `login_debian_retry` relaunches OpenCode/shell [PROVEN]
- Where: `1953-1961`, callers 2121/2126/2128/2131/2133. New in v2.2 (absent
  in v2.1.0, which called `login_debian` once).
- Any rc 1–125 retries the **whole login**: OpenCode exits 1 → immediately
  reopens; Debian shell exits with last-command status 3 → shell reopens;
  failed update/tools run twice (minutes). Reproduced: rc=1 → 2 login calls;
  shell rc=3 → 2 calls; rc=0 → 1 call. User cannot close a crashing OpenCode;
  crash-loop guard (2138) only sees the second exit.
- Patch: retry only on proot-option failure signature, never for run/shell:
```bash
login_debian_retry() {
  # Only install/update-style modes may retry, and only when proot itself
  # rejected the options (inside.sh never started). run/shell: never retry —
  # a nonzero exit there is OpenCode/the user's shell exiting.
  case "${1:-}" in run|shell) login_debian "$@"; return $? ;; esac
  local rc=0; login_debian "$@" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -lt 126 ] && [ ! -f "$STATE/.inside-started" ]; then
    rm -f "$STATE/proot-login-opts" 2>/dev/null || true
    login_debian "$@" || rc=$?
  fi
  return "$rc"
}
```
  (`.inside-started` touched by inside.sh at startup; or capture proot stderr
  to a temp file and grep for `unknown option|unrecognized`.)

### C7. Launch lock only for `auto`; concurrent installer/Tor races [RISK, code-clear]
- Where: lock at `206-223` (auto only); installer gate 1986 also fires for
  `run`/`direct`; `setup_new_ip` 1087 has **no lock at all** (only daemon
  rotation uses `ip-rotate`, 1368).
- Scenario: first install running in session 1 (auto). User opens session 2,
  runs `oc` → second `first_install_ui`: concurrent apt/dpkg, proot-distro
  install, vault restore/snapshot, `start_tor_fresh` killing the other's Tor
  and `rm -rf tor-data` under a running Tor. Same for `opencode-repair`,
  `new-ip` vs auto launch, `snapshot` vs weekly snapshot is locked but
  restore (1713) is not locked against anything.
- Patch:
```bash
# Extend the launch lock to every mode that can install or restart Tor:
case "$MODE" in
  auto|run|direct|update|shell|tools|repair|new-ip|snapshot|restore)
    if ! lock_acquire launch; then
      echo "OpenCode setup/launch is already running in another session."
      sleep 3; exit 0
    fi
    trap 'rm -f "$STATE/running.pid"; lock_release launch' EXIT ;;
esac
# …but run/shell attaching to an existing tmux session while auto holds the
# lock is a legitimate flow: only take the lock when installed marker is
# missing OR mode is repair/snapshot/restore/new-ip. Implement that split.
# setup_new_ip: wrap body in lock_acquire ip-rotate (wait-free: if held,
# return 1 and let the holder's proxy.env stand).
```

### C8. No upgrade/migration gate; v2.1 state suppresses all re-setup [RISK]
- Where: `31` `APP_VERSION` (only written to state.json/meta, never compared);
  markers `installed`, `tools-installed` (inside), `last-termux-upgrade`
  (761-768, weekly only in update mode), `proot-login-opts` cache (1935,
  keyed only on proot-distro mtime-seconds).
- Java refreshes run.sh/inside.sh/wrappers every launch (OpenCodeSetup.java
  `copyAsset`/`writeExecutable`, atomic) — good. But: host packages never
  upgrade on auto launch; new config keys are never appended to an old
  config.env (defaults work, but `opencode-config` show hides them);
  `.bashrc` hook is **never updated once the marker exists**
  (OpenCodeSetup `appendHookIfMissing` returns early) — an old/broken hook
  from v2.1/vault-restore persists forever; vault snapshot includes `.bashrc`
  and old `usr/bin` wrappers, restore resurrects them (Java re-fixes wrappers
  next launch, hook never).
- Patch (run.sh side): version stamp + one-time migrations:
```bash
# after load_config, before MODE dispatch:
_prev_ver="$(cat "$STATE/app-version" 2>/dev/null || echo 0)"
if [ "$_prev_ver" != "$APP_VERSION" ]; then
  rm -f "$STATE/proot-login-opts" "$STATE/tor-fail-at" 2>/dev/null || true
  # append any missing config keys with defaults (parse_config already
  # defaults them; this makes them visible/editable)
  for _k in $CONFIG_KEYS; do
    grep -qE "^[[:space:]]*$_k=" "$STATE/config.env" 2>/dev/null || \
      printf '%s=%s\n' "$_k" "${!_k}" >> "$STATE/config.env"
  done
  atomic_echo "$APP_VERSION" "$STATE/app-version" || true
  log "Upgraded launcher $_prev_ver -> $APP_VERSION; caches refreshed."
fi
```
  Java side (note for parent): version the bashrc hook marker
  (`# >>> opencode-cli-apk v2 >>>`) and replace the block when version differs.

---

## HIGH

### H1. Lock stealing: empty pid + age>5 steals a LIVE lock; young empty pid wedges [PROVEN]
- Where: `67-95` `lock_acquire`. Reproduced both: lock dir with empty pid
  file aged 10s → second acquire succeeds (steals) even if owner alive —
  exactly the disk-full case where owner's `printf > pid` failed (74/90,
  `|| true`). Two installers then race. Conversely empty pid aged <5s
  (killed between mkdir and pid write, fast reopen) → acquire fails → auto
  exits "already running" (209-214) with no retry.
- Also `$$` in subshells/background jobs is the **main** pid (proven:
  subshell `$$`=main, `BASHPID` differs). Locks taken in checkpoint subshell
  (2100), `run_ui` background job (vault_snapshot), etc. record the main
  pid: if that job is killed, lock looks owned by live main process and
  later same-launch `project_sync_to_vault` silently skips (lock held by
  itself). `lock_release` in subshell also matches main pid.
- Patch:
```bash
lock_acquire() {
  local dir="$STATE/.lock-$1" pid="" age=0 now mtime tries=0
  while [ "$tries" -lt 3 ]; do
    if mkdir "$dir" 2>/dev/null; then
      printf '%s\n' "$BASHPID" > "$dir/pid" 2>/dev/null || { rm -rf "$dir"; return 1; }
      return 0
    fi
    pid="$(cat "$dir/pid" 2>/dev/null || true)"
    if is_uint "$pid" && { pid_is "$pid" "run.sh" || pid_is "$pid" "inside.sh"; }; then
      return 1
    fi
    now="$(date +%s)"; mtime="$(stat -c %Y "$dir" 2>/dev/null || echo "$now")"
    is_uint "$mtime" || mtime="$now"; age=$((now - mtime))
    # Empty pid: owner may be starting (young) or pid-write failed (old).
    # Wait briefly for a young lock instead of failing the launch; only
    # steal empty-pid locks when old AND re-check pid is still empty.
    if [ -z "$pid" ] && [ "$age" -le 5 ]; then sleep 1; tries=$((tries+1)); continue; fi
    if mv "$dir" "$dir.stale.$BASHPID" 2>/dev/null; then
      rm -rf "$dir.stale.$BASHPID" 2>/dev/null || true
      continue   # loop to mkdir; only one stealer wins
    fi
    return 1
  done
  return 1
}
lock_release() { local dir="$STATE/.lock-$1" pid=""
  pid="$(cat "$dir/pid" 2>/dev/null || true)"
  [ "$pid" = "$BASHPID" ] && rm -rf "$dir" 2>/dev/null; return 0; }
```
  Note: `BASHPID` in a pipeline/function still identifies the executing
  (sub)shell — that is the process that must be alive for the lock to mean
  anything. Audit `ip_daemon_loop` pid file (1402, main process, `$$` fine
  but switch to `$BASHPID` for consistency) and `atomic_write` temp name
  (40: `$$` → `$BASHPID`, else concurrent subshells of one parent share a
  temp path and truncate each other's writes).

### H2. `pid_is` substring matching: recycled PID false-positives [PROVEN]
- Where: `54-66`. Proven: a process with cmdline `less …/session-history.log`
  matches `pid_is … "tor"` (his**tor**y) → `tor_running` true for a dead Tor:
  watchdog never restarts Tor, `setup_new_ip` rotates a corpse, direct
  fallback after ~1min. Same class: any editor/grep/tail mentioning `run.sh`
  holds locks "alive"; `start_tor_fresh`/`stop_ip_daemon` then `kill` that
  recycled pid (1030-1045, 1478-1495 — kill target taken from pid file).
  Empty cmdline = dead (zombie proven) is correct for locks but also fires
  if `/proc/<pid>/cmdline` is unreadable for a live process → live locks
  stolen/deleted by `auto_repair_fast` (1851-1858) on *any* invocation
  (status, daemon spawn, snapshot).
- Patch: match anchored tokens, not substrings:
```bash
pid_is() { # pid_is <pid> <exact-token-or-path-suffix>
  is_uint "${1:-}" || return 1
  kill -0 "$1" 2>/dev/null || return 1
  local cmd="" tok
  cmd="$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null || true)"
  [ -z "$cmd" ] && return 1
  for tok in $cmd; do
    case "$tok" in "$2"|*/"$2") return 0 ;; esac
  done
  return 1
}
# callers: pid_is "$pid" tor ; pid_is "$pid" run.sh ; pid_is "$pid" inside.sh
# (tor cmdline token is .../bin/tor or tor; run.sh token is the script path)
```
  Verify on device what tor's argv[0] looks like after daemonize before
  shipping; keep a fallback `case " $cmd " in *" tor -f "*)` if needed.

### H3. Ctrl-C during installer orphans the stage command [PROVEN mechanism]
- Where: `367-372` `ui_enter` trap, `413-463` `run_ui` (backgrounds stage,
  443). Non-interactive bash sets SIGINT ignored in background jobs; proven
  with killpg simulation: parent exits 130 via trap, background child
  completes orphaned. So Ctrl-C during apt/proot-distro/tar stage: run.sh
  exits, lock released, **apt keeps running** holding dpkg lock; reopening
  starts a second installer whose apt fails "Could not get lock" → retry×3
  → stage failed → exit 1. Or two proot-distro installs race the rootfs.
  `ui_leave` (374-383) also does `trap - INT TERM`, deleting any outer trap;
  after installer, Ctrl-C in `ensure_storage` wait (481-488, cursor hidden)
  or `setup_new_ip` leaves hidden cursor / alt-screen state behind. A
  signal-9 in alt-screen leaves the *next* shell in alt-screen — looks like
  a blank/broken app until a UI mode runs again.
- Patch (outside UI functions): in auto dispatch, install terminal-restore
  EXIT trap and re-arm INT/TERM after `first_install_ui` returns; in
  `first_install_ui` callers, on failure check for orphan apt/dpkg before
  returning:
```bash
# auto lock block (206-223), extend EXIT trap:
trap 'printf "\033[?25h\033[?1049l"; rm -f "$STATE/running.pid"; lock_release launch' EXIT
# after first_install_ui success/failure in dispatch (1988):
trap 'printf "\033[?25h\033[?1049l"; exit 130' INT TERM
```
  Real fix for orphan stage needs `run_ui` to kill its child on INT — that
  touches a UI function; flag for parent: if UI byte-identical is absolute,
  mitigate by checking dpkg lock holder in `repair_dpkg` and waiting up to
  120s for it instead of failing apt.

### H4. Checkpoint background job: kill only kills the subshell [PROVEN]
- Where: `2096-2107`. `( project_auto_commit; project_sync_to_vault ) &`,
  20s wait, `kill $_ckpt`. Proven: external child (git/tar) of the function
  subshell orphans and completes; the *next* function never runs; lock dir
  (owner pid = main `$$`, see H1) and git `index.lock` stay held. Orphan tar
  can finish **after** the post-exit sync and overwrite the newer vault
  project archive with an older snapshot (distinct tmp names, last mv wins).
  Checkpoint also runs on *every* auto launch (comment says "if killed",
  code is unconditional) — git status + project find + possible tar compete
  with Tor/OpenCode startup for IO and phantom-process budget.
- Patch:
```bash
# Only checkpoint if previous session actually died:
if [ "$MODE" = "auto" ] && [ -f "$STATE/installed" ] && [ -f "$STATE/.prev-killed" ]; then
  rm -f "$STATE/.prev-killed"
  ( project_auto_commit >/dev/null 2>&1; project_sync_to_vault >/dev/null 2>&1 ) &
  _ckpt=$!
  for _i in $(seq 1 20); do kill -0 "$_ckpt" 2>/dev/null || break; sleep 1; done
  if kill -0 "$_ckpt" 2>/dev/null; then
    # Kill the whole tree, not just the subshell:
    pkill -TERM -P "$_ckpt" 2>/dev/null || true
    kill "$_ckpt" 2>/dev/null || true
    sleep 1; pkill -KILL -P "$_ckpt" 2>/dev/null || true
  fi
fi
# .prev-killed: set in auto lock block when running.pid owner is dead
# (existing check at 215-221); cleared on clean exit in EXIT trap.
```
  (`pkill` is procps, in Termux bootstrap; guard with `command -v pkill`.)

### H5. Post-exit work is unbounded and holds the launch lock [RISK]
- Where: `2170-2179` auto exit path: `crash_loop_guard` (may foreground
  `login_debian install-opencode`, 2165), `project_auto_commit` (1521,
  git hooks/gpgsign can prompt/hang on the tty, huge repo status),
  `project_sync_to_vault` (617, full project tar.gz if changed, no disk
  guard, nested `node_modules` not excluded), `vault_auto_snapshot_if_due`.
  Quitting OpenCode can hang minutes; reopening meanwhile says "already
  running". If user detaches tmux instead of quitting, this commits/tars
  half-edited live work.
- Patch: time-box each with `timeout` and release lock before the slow parts:
```bash
if [ "$MODE" = "auto" ]; then
  crash_loop_guard
  timeout 60 bash -c 'project_auto_commit' 2>/dev/null || true  # needs export -f; or:
  ( project_auto_commit; project_sync_to_vault ) & _post=$!
  for _i in $(seq 1 30); do kill -0 "$_post" 2>/dev/null || break; sleep 1; done
  kill "$_post" 2>/dev/null || true   # + pkill -P as in H4
  vault_auto_snapshot_if_due
  …
fi
```

### H6. `atomic_write` is not atomic-safe for all dest shapes [PROVEN]
- Where: `40-48`. Proven: dest is a directory → `mv tmp dest` moves temp
  **inside** dest, returns 0. Temp name uses `$$` (shared by subshells, H1).
  No fsync of file or directory (signal-9/power loss can revert/zero it).
  Permissions reset to umask on every write (config/proxy/state). Producer
  failure in a pipeline still installs partial content
  (`sha256sum | atomic_write` installs empty file on sha failure, 550-552).
  Symlinked temp path is followed/truncated.
- Patch:
```bash
atomic_write() {
  local dest="$1" tmp="$1.tmp.$BASHPID"
  [ -d "$dest" ] && return 1
  rm -f "$tmp" 2>/dev/null || true
  if cat > "$tmp" 2>/dev/null && mv -f "$tmp" "$dest" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}
```

### H7. `login_debian` option probing incomplete; `--termux-home` fallback broken [RISK]
- Where: `1932-1952`. Probes `--shared-home` and `--kernel`, but blindly
  passes `--shared-tmp` and `--work-dir /root/opencodefiles`. Old
  proot-distro (existing install, host packages never auto-upgraded, C8)
  rejecting either → every login fails rc<126 → retry same args → exit.
  If `--shared-home` is absent, fallback `--termux-home` still runs
  `/root/.opencode-apk/inside.sh`, which does not exist under termux-home
  semantics (script lives in host home) and `/root/opencodefiles` may not
  exist → login fails before inside.sh. Cache keyed on binary mtime-seconds
  only; same-second package replace keeps stale options.
- Patch: probe every option used; build argv from what exists; if shared-home
  unavailable, copy inside.sh+config into rootfs `/root/.opencode-apk` first
  (host can write `$PREFIX/var/lib/proot-distro/containers/debian/rootfs/root/`)
  or fail with a clear "update proot-distro: pkg upgrade" message. Include
  `proot-distro --version` output in cache stamp.

### H8. `ensure_debian` download chain can loop forever / destroy partials [RISK]
- Where: `783-887`. Source 5 `retry proot-distro install debian` (885) has
  **no timeout** and cannot succeed if manual extraction already created the
  container dir (870-880) — 3 retries then fail; next launch deletes partial
  and re-downloads everything (file was `rm -f` after tar "success" even
  when `debian_ok` false, 877). `timeout 120 proot-distro install debian:12`
  (815) kills the parent, child downloader may orphan and recreate the
  container dir after the `rm -rf` (820-821), racing source 2. Stale
  `debian-rootfs.tar.xz` partial download is treated as "bundled rootfs"
  (801) on next attempt. Checksum skipped entirely if SHA256SUMS fetch fails
  and `xz` missing (xz is only background-installed when critical set
  present, 757-759).
- Patch: `timeout 600` on source 5; only `rm -f "$file"` after `debian_ok`;
  `proot-distro remove` + verify container dir gone before each source;
  treat bundled file as bundled only if a `.bundled` marker from Java exists;
  make xz part of the critical check when Debian is not yet installed.

### H9. Config parser traps: duplicate via `config set`, `false`→on, huge numbers [PROVEN]
- Where: `138-186`, `1646-1700` `config_cmd`.
  - Proven: config with leading-space key (` TOR_ENABLED=1`, valid per
    `config_valid`/`parse_config`) + `opencode-config set TOR_ENABLED 0`:
    `grep -vE "^TOR_ENABLED="` doesn't remove the spaced line → duplicate
    keys → next `load_config` declares whole config corrupt and resets it
    to backup/defaults, losing all settings.
  - Proven: `TOR_ENABLED=false|yes|True|off` sanitizes to **1** (Tor on) —
    opposite of user intent; same for every boolean defaulting to 1.
  - Proven: `IP_RENEW_SECONDS=99999999999999999999` → integer-expression
    errors on every launch (178-179), value unclamped → daemon sleeps
    effectively forever; `VAULT_AUTO_SNAPSHOT_DAYS` huge → multiplication
    overflow in due-check (1585).
  - Inline comment `TOR_ENABLED=0 # off`, `KEY= value`, BOM, quoted values →
    whole-config reset (validity regex 140). `.bad-*` copies accumulate
    unbounded.
- Patch:
```bash
# config_cmd set: remove spaced variants too
grep -vE "^[[:space:]]*$key=" "$STATE/config.env" > "$tmp" 2>/dev/null || true
# load_config sanitize: accept common booleans, clamp by length first
for v in TOR_ENABLED UPDATE_CHECK VAULT_ENABLED UI_ENABLED IP_RENEW_ENABLED AUTO_COMMIT; do
  case "${!v:-}" in 0|1) ;; false|no|off|False|FALSE) printf -v "$v" '%s' 0 ;; *) printf -v "$v" '%s' 1 ;; esac
done
is_small_uint() { is_uint "${1:-}" && [ "${#1}" -le 9 ]; }
is_small_uint "${IP_RENEW_SECONDS:-}" || IP_RENEW_SECONDS=120   # etc.
# config_valid: allow trailing comment: …*([[:space:]]+#.*)?$
# prune config.env.bad-* to newest 3 in auto_repair_fast
```

### H10. Vault restore/snapshot hazards on the launch path [RISK]
- Where: `493-576` snapshot, `589-615` restore, `580-587` `tar_members_safe`,
  `1713-1732` `restore_cmd`.
  - `tar_members_safe` loads the entire member list into a variable + a
    second full `tar -tvzf` pass; with `vault_verify` (gzip -t + sha256)
    restore is 4 passes over multi-GB — slow, RAM-heavy, signal-9 bait on
    first launch. Hardlink members are not checked (proven: hardlink to
    `/etc/passwd` accepted; GNU tar strips `/` and fails here, but hardlink
    to an existing file under FILES_ROOT + later overwrite member is not
    excluded). `link to` format not matched by the ` -> ` grep.
  - Snapshot excludes locks/pids but **not** `tor.pid`, `state.json`,
    `proot-login-opts`, `install.log`, `ip-daemon.log`, config `.bad-*`:
    restore resurrects stale pid/cache/log state (auto_repair mostly cleans
    pids; proot cache stamp may then match a different binary).
  - `restore_cmd system` extracts over live `usr`+`home` with Tor/daemon/
    tmux possibly running, no lock, no stop — binary/config corruption.
  - Snapshot disk guard (505-515) uses previous snapshot size; first snapshot
    guard is 1GB while actual tar can be several GB → fills /sdcard to zero.
    `project_sync_to_vault` has no disk guard at all and keeps prev+tmp+final.
  - `project_restore_from_vault` (651) `cp -a` pre-restore copies accumulate
    forever, never pruned — disk-full loop feeding C4/H8 failures.
- Patch: stream member check (`tar -tzf | grep -qE …` with pipefail-free
  early exit), reject `link to (/|\.\.)` too; add missing excludes; take
  launch lock + stop daemon/Tor in `restore_cmd`; snapshot guard =
  `du -sb usr+home` estimate vs free space; prune `opencodefiles.pre-*`
  to newest 2 in `auto_repair_fast`.

### H11. `auto_repair_fast` runs on every invocation and can block/delete live state [RISK]
- Where: `1834-1895`, called 1967 for all modes except repair (deep_repair
  calls it too), plus crash guard. `rotate_logs` may gzip a >50MB
  session-history on a mere `status` call (1786-1832); stale-lock sweep
  deletes locks whose owner fails `pid_is` (H2 false-negative = live lock
  deleted); stale `proxy.env` deleted if Tor momentarily not running
  (daemon spawn race → new session direct); Debian `resolv.conf` rewritten
  whenever no IPv4 nameserver line (breaks IPv6-only / intentionally empty
  resolv.conf, and writes through a possible symlink in rootfs).
- Patch: skip `rotate_logs`+lock sweep for read-only modes
  (help/status/disk/config/logs/verify/search-history/my-ip/ip-history);
  only sweep locks older than 60s; don't delete proxy.env in ip-daemon mode.

---

## MED

### M1. Dispatch order / mode semantics
- `189-204`: unknown arg → `run` without shift (good for `oc --help`), but
  mode names shadow OpenCode args (`oc version|update|status…` never reach
  OpenCode). `shell/backup/export/…` silently ignore extra args.
- `version` mode triggers full `ensure_debian` download (2088) instead of
  printing a version; internal `login_debian version` probes (1983, 710, 728)
  run inside.sh `version`, which itself may update-check/install OpenCode —
  a "probe" with network side effects on the launch path.
- `new-ip` always exits 0 and claims success even when Tor failed (2083-2086);
  `my-ip` prints blanks offline, exit 0 (2052-2055); `doctor` can hang
  ~50s offline (direct+exit IP) + full vault hash first time (1158-1185).
- Patch: propagate `setup_new_ip` rc in new-ip with honest message; move
  read-only modes above package gate (C4); document mode shadowing in help.

### M2. `fix_mirror` fights the user every launch [RISK]
- `247-260`: any sources.list not matching the Cloudflare line is overwritten
  (original saved once). User on a filtered network who set a working mirror
  gets reverted to a blocked mirror → apt fails → C4 exit. Doctor also calls
  it (2031) — a diagnostic that mutates config.
- Patch: only write sources.list if missing/empty or `OPENCODE_FORCE_MIRROR=1`;
  never from doctor.

### M3. Background optional apt every launch [RISK]
- `757-759`: if git/tmux/xz missing, every launch spawns `(timeout 180
  apt-get install …) &` — no lock, no nohup/setsid, races foreground apt
  (dpkg lock), orphans on session close, burns network/battery, phantom
  processes. Host `tmux` is never used by run.sh at all; host `git` missing
  silently disables auto-commit (1523) forever if bg install keeps failing.
- Patch: attempt at most once/day (stamp file like tools-topup), under
  `lock_acquire host-apt`, and drop tmux from the list.

### M4. Tor details
- `976-1026`: `tor_running` check inside bootstrap loop can return 1
  immediately if pidfile not yet written after daemonize (race). Torrc/log
  written non-atomically (`cat >`, `: > tor.log` truncates under a still-
  dying Tor). Bridges file: `grep '^bridge '` lines appended unsanitized.
- `1053-1085` `new_identity`: NEWNYM wait computed from `last-newnym` file;
  clock skew/future stamp → no wait → rate-limited rotation silently ignored.
- `1112-1135`: after final rotation, `GEO_CC/CITY/COUNTRY` describe the
  *previous* IP while `ip` is new — wrong country warning/log, possible
  avoided-country exit accepted. Latency probe runs even when ip empty.
- `setup_new_ip` removes `proxy.env` up front: if it then fails, an existing
  tmux/OpenCode session keeps dead proxy env while new shells go direct —
  split-brain networking. `direct` mode (2123-2126) likewise doesn't affect
  an existing tmux session's env.
- Patch: wait up to 5s for pidfile before declaring death; re-run geo after
  loop if ip changed; only rm proxy.env once outcome known.

### M5. `ensure_storage` 90s wait, repeated [RISK]
- `472-491`: 45×2s permission wait inside first-install and snapshot modes;
  if marker never sets (C3) it repeats every launch. `vault_writable`
  (465-470) creates/removes `.write-test` on FUSE /sdcard on every call
  (many callers, incl. every-2s poll) — slow, racy between processes.
- Patch: cache vault-writable verdict per process; shorten wait to 30s with
  clear "continuing without vault" (already the outcome).

### M6. Disk-full / low-disk handling gaps
- `preflight` (889-905) only gates first install; existing install with
  <500MB free just logs (1890) then apt/tar/git fail in confusing places.
  `free_kb` (47) `df -kP | awk NR==2 $4` breaks if df wraps or path is a
  FUSE mount with spaces. `rotate_logs` fallback truncates logs to tail
  even when archive failed due disk — destroys evidence.
- Patch: warn-and-continue is right for launch, but skip checkpoint/sync/
  snapshot work when free <500MB instead of attempting and failing mid-tar.

### M7. Clock-skew / future-timestamp backoffs never expire
- Stamps compared as `now-last`: `tools-topup-attempt` (inside), 
  `vault-snapshot-attempt/at` (1571), `last-termux-upgrade` (764),
  `project-sync-at` mtime (630: future stamp → sync skipped until files
  newer than the future), `crash-count` first-seen (2155). Device clock set
  forward then corrected → features silently off for days.
- Patch: treat `last > now+3600` as 0 everywhere (one helper `stamp_age`).

### M8. Quoting / word-splitting [PROVEN minor]
- `prune_old_backups` (1268-1275): `for f in $(ls -t "$dir"/$pat)` — proven
  miscounts/deletes wrong entries when a backup filename contains spaces.
  Same pattern `rotate_logs_inner` archive prune (1824). `clean_cmd`
  `rm -rf "$HOME/.cache"/*` follows a symlinked `.cache`. `import_cmd`
  unzip path check (1753) misses symlink entries. `search_history_cmd`
  joins args with spaces (fine) but grep pattern is fixed-string (good).
- Patch: `find "$dir" -maxdepth 1 -name "$pat" -printf '%T@ %p\n' | sort -rn`
  or null-delimited loops; refuse symlinked cache dir.

### M9. Stock-bootstrap command assumptions
- Before any pkg install, run.sh uses: date/cat/mv/rm/mkdir/tr/stat/df/awk/
  grep/sed/cut/sort/uniq/cp/cmp/sleep/stty/seq/tail/head/ls/find/touch/nice/
  tar/gzip/sha256sum/du/basename/dirname/od/timeout/chmod/ln/dpkg/apt-get/
  termux-wake-lock/getprop(system). All are in Termux bootstrap except
  `proot` (dependency of proot-distro, used 807/873), `xz` (C4/H8),
  `zip/unzip` host (export falls back to Debian; import zip just fails,
  1752), `pkill` if H4 patch adopted (procps is bootstrap). `termux-wake-lock`
  (200-204) has no timeout — a wedged TermuxService broadcast blocks
  launch before the lock is even taken. `stat -c`, `find -mmin/-newer/
  -print0`, `head -c`, `od -An -tx1` are GNU-isms fine on Termux/Debian.
- `PATH` (26): bash supplies a default if unset (proven env -i works), but
  `PATH=""` yields trailing colon = current-dir in PATH. Patch:
  `export PATH="$PREFIX/bin:${PATH:-/usr/bin:/bin}"` and strip empty entries.
- Locale: no `LC_ALL` pinning; `grep [A-Z]`, `sort`, awk decimal parsing of
  curl `time_total` are locale-sensitive in theory; Termux default C.UTF-8
  makes this LOW. Unicode spinner/truncation `%.64s` can split multibyte.

### M10. `ui_width` COLUMNS crash (UI-adjacent, patch outside UI) [PROVEN]
- `ui_width` (in UI block): non-numeric exported `COLUMNS=abc` → integer
  errors, returns `abc`, then `bar_w=$((w-18))` under `set -u` dies
  (`abc: unbound variable`, proven with extracted logic). Also `stty size`
  reads stdin; redirected stdin → COLUMNS fallback.
- Patch without touching UI: sanitize at startup:
  `case "${COLUMNS:-}" in ''|*[!0-9]*) unset COLUMNS ;; esac`

---

## LOW

- L1. `banner` printed before help/disk/config/etc. when installed (1994) —
  noise in scripted use. `log()` echoes to stdout *and* backend.log (33-36):
  config-corrupt and low-disk warnings appear before banner, and `log` lines
  pollute `$(…)` captures if ever called in command substitution.
- L2. `running.pid` removal in EXIT trap is unconditional (222): if lock was
  stolen, first process deletes second's running.pid. Guard by pid compare
  like `lock_release`.
- L3. `write_state_json` (1324) interpolates `$PROJECT/$VAULT` unescaped —
  quote/backslash in env override breaks JSON. `free_kb` pipeline in heredoc
  runs per write.
- L4. `ip_daemon_loop` (1396): config re-read via grep each cycle bypasses
  sanitization (duplicate keys: last wins here, invalid in load_config);
  `sleep & wait` + TERM trap exits 0 but EXIT trap then runs lock_release —
  fine; daemon has no max lifetime/log rotation of its own (rotate_logs
  covers ip-daemon.log only when another mode runs).
- L5. `crash_loop_guard` (2138): missing/non-numeric `at` counts as fresh
  crash; repair install runs foreground after exit (H5). `[ code -eq 130 ]
  || [ code -eq 143 ] && return` relies on left-assoc — correct but fragile.
- L6. `ensure_gitignore_safety`/`project_auto_commit` (1506-1569): git
  `status` on every exit + checkpoint; `.env.example` force-added even if it
  contains real secrets; token scan regex misses many token shapes (by
  design, note only).
- L7. `vault_status`/`doctor`/`verify` full-hash multi-GB archives;
  `vault_verify_cached` (1187) only used by doctor. Cache key size+mtime
  can false-hit after same-size replacement within same second.
- L8. Arrays under `set -u`: `"${kernel_opt[@]}"` empty is fine on bash ≥4.4
  (Termux bash 5); `"${UI_STAGES[@]}"` empty likewise. No unbound-variable
  paths found besides C1/M10: all CONFIG_KEYS are defaulted by sanitize
  loops; GEO_* set before use except M4 staleness; positional params guarded
  (`${1:-}`) at dispatch and in helpers (`is_uint`, `free_kb`, `vault_verify`
  $2). `local` declarations are assigned before use in all launch paths read.

## v2.1.0 → v2.2.x regressions (run.sh)
| Change | Effect |
|---|---|
| `login_debian_retry` added | C6 double launch (new) |
| Checkpoint bg commit/sync + kill | H4 orphan/lock (new) |
| `pid_is` empty-cmdline=dead + substring | H2 false pos/neg (v2.1: plain `kill -0`, PID-reuse false-alive) |
| git/tmux/xz → background optional | M3; host git may never arrive; xz not guaranteed for Debian chain |
| Tor: guards kept, NEWNYM rate-limit, deadline 75 | Better, but C5 hang remains; data wipe on failure retained |
| Config: whitelist parser vs sourcing | Safer; H9 reset traps remain |
| Lock steal via mv, owner-checked release | Better; H1 empty-pid hole remains |
| `debian_ok` + installed-keep | C2 stuck state (v2.1 ensure_debian similar shape; verify parent-side) |
| Modes help/disk/verify/config/… added above apt gate | Good; status/backup/etc. still below gate (C4) |

## Suggested fix order for v2.2.2
1. C1, C3, C6 (small, proven, launch-blocking)
2. C4 + M1 dispatch reorder, C5 Tor budget/fail-stamp
3. C2 repair path, C7 lock scope, C8 version stamp
4. H1/H2 lock+pid_is, H4 checkpoint, H6 atomic_write, H9 config
5. H3/H5/H7/H8/H10/H11, then MED/LOW as time allows

## Not verified (needs device)
- tor argv[0] after daemonize (H2 patch), proot-distro option set on the
  installed version (H7), `/proc/<pid>/cmdline` readability for proot
  children, termux-wake-lock blocking behaviour, tmux attach races inside
  Debian (inside.sh domain), packaging/resource-ID root cause (separate).
