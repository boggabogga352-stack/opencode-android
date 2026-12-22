#!/data/data/com.termux/files/usr/bin/bash
# OpenCode Web launcher (host side, Termux). Final launch opens
# the official OpenCode web UI (serve on 127.0.0.1:4096) in a WebView. Installer UI inspired by
# charmbracelet/gum + lipgloss, ora, cli-progress and indicatif patterns.
#
# Fixes for "[Process completed (signal 9)]" on Android 12+/16:
#  - Mirror is pre-selected and TERMUX_PKG_NO_MIRROR_SELECT=1, so `pkg`
#    never spawns its 10 parallel mirror-check curls (phantom-process
#    killer bait).
#  - apt runs with low parallelism / single queue.
#  - No permission dialogs during first install (Java side gates them
#    on the installed marker), so the app is never backgrounded mid-install.
#  - Every stage is idempotent + dpkg is repaired first, so if Android
#    kills the session anyway, reopening resumes where it stopped.
#
# OpenCode launches on a direct connection. (The public-IP system
# was removed in v2.3.0; legacy state is cleaned up on launch.)
set -u
umask 077
# A non-numeric exported COLUMNS crashes the installer width math (set -u).
case "${COLUMNS:-}" in ''|*[!0-9]*) unset COLUMNS ;; esac
export PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
export HOME="${HOME:-/data/data/com.termux/files/home}"
# Relative HOME/PREFIX would make STATE/PROJECT relative and break
# every lock/path check below: fall back to the real Termux paths.
case "$HOME" in /*) ;; *) HOME="/data/data/com.termux/files/home" ;; esac
case "$PREFIX" in /*) ;; *) PREFIX="/data/data/com.termux/files/usr" ;; esac
export HOME PREFIX
case "$HOME" in /|'') echo "ERROR: HOME is not usable ($HOME)."; exit 1 ;; esac
case "$PREFIX" in /|'') echo "ERROR: PREFIX is not usable ($PREFIX)."; exit 1 ;; esac
export PATH="$PREFIX/bin:${PATH:-/usr/bin:/bin}"
case "$PATH" in *::*|*:) PATH="$(printf '%s' "$PATH" | sed 's/::*/:/g;s/:$//')"; export PATH ;; esac
export TERMUX_PKG_NO_MIRROR_SELECT=1
export DEBIAN_FRONTEND=noninteractive
export GIT_TERMINAL_PROMPT=0
STATE="$HOME/.opencode-apk"
# Direct connection only: never inherit a proxy route.
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
PROJECT="$HOME/opencodefiles"
APP_VERSION="2.7.0"
# Corrupt state shape (STATE/PROJECT is a regular file after a bad
# restore/sync) must never kill or wedge launch: move it aside intact
# and recreate the directory, so setup can resume.
for _d in "$STATE" "$PROJECT"; do
  if [ -e "$_d" ] && [ ! -d "$_d" ]; then
    mv "$_d" "$_d.bad-$(date +%s)-$BASHPID" 2>/dev/null || true
  fi
done
if ! mkdir -p "$STATE" "$PROJECT" 2>/dev/null || [ ! -d "$STATE" ] || [ ! -d "$PROJECT" ]; then
  echo "ERROR: cannot create $STATE / $PROJECT (storage full or read-only?)."
  echo "Your vault /sdcard/.opencode-cli is untouched. Free space and reopen."
  exit 1
fi
chmod 700 "$STATE" 2>/dev/null || true
# While the installer dashboard owns the screen (first install not
# finished yet, or the daemon/viewer explicitly), log() is file-only:
# chatter like "detached via setsid" must never print over the UI
# (v2.2.5 device bug). Everything still lands in backend.log.
UI_QUIET=0
[ -f "$STATE/installed" ] || UI_QUIET=1
log() {
  # File-only, always (v2.3.0): screen gets ui_* cards, never raw
  # timestamped log lines. View with opencode-logs (pretty viewer).
  printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$STATE/backend.log" 2>/dev/null || true
}
# --- Detached spawn (v2.2.5): device bug was "setsid unavailable;
# running installer inline" -- the Termux host bootstrap has no
# setsid (util-linux is not preinstalled), so the background
# installer daemon never started and closing the app stopped setup.
# spawn_detached tries, in order: setsid, python3 os.setsid, perl
# POSIX::setsid, busybox setsid, and finally nohup + ignored SIGHUP
# + disown (coreutils nohup is in the bootstrap, so even a fresh
# install before the packages stage gets a daemon that survives
# the terminal session dying). Every path execs the real command
# in the same pid (identity/state/lock checks unchanged), ignores
# SIGHUP, detaches stdin, and disowns the job. Sets DETACHED_PID
# and DETACHED_METHOD; returns 1 only if there is nothing to run.
DETACHED_PID=""
DETACHED_METHOD=""
spawn_detached() { # spawn_detached <logfile|-|/dev/null> <cmd...>
  local _log="${1:-/dev/null}"; shift
  DETACHED_PID=""; DETACHED_METHOD=""
  [ $# -ge 1 ] || return 1
  local -a _pre=()
  if command -v setsid >/dev/null 2>&1; then
    _pre=(setsid); DETACHED_METHOD="setsid"
  elif command -v python3 >/dev/null 2>&1; then
    _pre=(python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])')
    DETACHED_METHOD="python3-setsid"
  elif command -v perl >/dev/null 2>&1; then
    _pre=(perl -MPOSIX -e 'POSIX::setsid(); exec { $ARGV[0] } @ARGV; exit 127')
    DETACHED_METHOD="perl-setsid"
  elif command -v busybox >/dev/null 2>&1 && busybox setsid true 2>/dev/null; then
    _pre=(busybox setsid); DETACHED_METHOD="busybox-setsid"
  elif command -v nohup >/dev/null 2>&1; then
    _pre=(nohup); DETACHED_METHOD="nohup"
  else
    DETACHED_METHOD="trap-hup"
  fi
  # Wrapper ignores SIGHUP before exec (ignored dispositions survive
  # exec), so even the no-setsid fallback cannot be killed by the
  # terminal session closing. exec keeps the pid = the real command.
  if [ "$_log" = "-" ]; then
    "${BASH:-bash}" -c 'trap "" HUP; exec "$@"' opencode-detached \
      ${_pre[@]+"${_pre[@]}"} "$@" < /dev/null &
  else
    "${BASH:-bash}" -c 'trap "" HUP; exec "$@"' opencode-detached \
      ${_pre[@]+"${_pre[@]}"} "$@" >> "$_log" 2>&1 < /dev/null &
  fi
  DETACHED_PID=$!
  disown "$DETACHED_PID" 2>/dev/null || true
  printf '%s Detached spawn (%s, pid %s): %s\n' \
    "$(date '+%F %T')" "$DETACHED_METHOD" "$DETACHED_PID" "$*" \
    >> "$STATE/backend.log" 2>/dev/null || true
  return 0
}
# --- v2.1 backend helpers: atomic writes, locks, guards (fail-safe) ---
# A signal-9 kill mid-write must never leave a truncated state/config file:
# write to a temp file in the same directory, then rename over the target.
atomic_write() { # atomic_write <dest>  (content on stdin)
  local dest="${1:-}" tmp=""
  [ -n "$dest" ] || return 1
  [ -d "$dest" ] && return 1
  tmp="$dest.tmp.$BASHPID"
  rm -f "$tmp" 2>/dev/null || true
  # noclobber: a pre-planted symlink at the temp path is never followed.
  if ( set -C; cat > "$tmp" ) 2>/dev/null && chmod 600 "$tmp" 2>/dev/null && \
     mv -f "$tmp" "$dest" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}
atomic_echo() { [ -n "${2:-}" ] || return 1; printf '%s\n' "${1:-}" | atomic_write "$2"; }
is_uint() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
is_small_uint() { is_uint "${1:-}" && [ "${#1}" -le 9 ]; }
# Epoch seconds are 10 digits (2026+): is_small_uint would reject every
# real timestamp, making age_since always "stale" and lock mtimes always "now". Epochs get their
# own bound (still capped so arithmetic can never overflow).
is_epoch() { is_uint "${1:-}" && [ "${#1}" -le 11 ]; }
free_kb() {
  local v
  v="$(df -kP "${1:-$HOME}" 2>/dev/null | awk 'NR==2{print $4}')"
  is_uint "$v" && printf '%s\n' "$v"
}
# Age of an epoch stamp, clamped: corrupt/huge/future stamps count as
# stale (huge age) so features recover instead of sleeping for a day.
age_since() { # age_since <epoch>
  local last="${1:-0}" now
  is_epoch "$last" || { echo 999999999; return 0; }
  now="$(date +%s)"
  if [ "$last" -gt $((now + 3600)) ]; then echo 999999999
  elif [ "$last" -gt "$now" ]; then echo 0
  else echo $((now - last)); fi
}
proc_start() { # proc_start <pid> -> /proc starttime field or empty
  is_uint "${1:-}" || return 0
  awk '{print $22}' "/proc/$1/stat" 2>/dev/null || true
}
kill_tree() { # kill_tree <pid>: kill the whole tree, grandchildren too
  is_uint "${1:-}" || return 0
  local pid="$1" pgid="" mypgid="" desc="" frontier="" next="" d="" sig
  pgid="$(awk '{print $5}' "/proc/$pid/stat" 2>/dev/null || true)"
  mypgid="$(awk '{print $5}' "/proc/$BASHPID/stat" 2>/dev/null || true)"
  # Checkpoint/post-exit work runs detached (own session/group when
  # a setsid method was available):
  # killing the group reaches tar's gzip / git's children, which a
  # direct-children-only kill orphaned to publish after the timeout.
  # Only when the target leads its group and it is not OUR group.
  if is_uint "$pgid" && [ "$pgid" = "$pid" ] && [ "$pgid" -gt 1 ] && \
     [ "$pgid" != "$mypgid" ]; then
    kill -TERM -- "-$pgid" 2>/dev/null || true
    sleep 1
    kill -KILL -- "-$pgid" 2>/dev/null || true
    kill -9 "$pid" 2>/dev/null || true
    return 0
  fi
  # Fallback (no setsid): collect ALL descendants before signalling,
  # so grandchildren are not orphaned when their parent dies first.
  if command -v pgrep >/dev/null 2>&1; then
    frontier="$pid"
    while [ -n "$frontier" ]; do
      next=""
      for d in $frontier; do
        next="$next $(pgrep -P "$d" 2>/dev/null || true)"
      done
      next="$(printf '%s' "$next" | tr -s ' ')"
      case "$next" in ''|' ') break ;; esac
      desc="$desc $next"
      frontier="$next"
    done
  fi
  for sig in TERM KILL; do
    for d in $desc; do kill -"$sig" "$d" 2>/dev/null || true; done
    if command -v pkill >/dev/null 2>&1; then
      pkill -"$sig" -P "$pid" 2>/dev/null || true
    fi
    kill -"$sig" "$pid" 2>/dev/null || true
    [ "$sig" = "TERM" ] && sleep 1
  done
  return 0
}
# A pid file alone is not proof: Android recycles PIDs fast after a
# signal-9 kill. Verify the process identity via /proc cmdline when
# readable; fall back to kill -0 only when /proc is unavailable.
pid_is() { # pid_is <pid> <exact-token-or-basename>
  is_uint "${1:-}" || return 1
  [ -n "${2:-}" ] || return 1
  kill -0 "$1" 2>/dev/null || return 1
  local cmd="" tok
  cmd="$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null || true)"
  # Empty cmdline = zombie/kernel/recycled PID: treat as dead so a
  # recycled PID can never wedge a lock or daemon check forever.
  [ -z "$cmd" ] && return 1
  # Anchored token match, never substring: a process viewing
  # session-history.log must not count as a daemon name match.
  for tok in $cmd; do
    case "$tok" in "$2"|*/"$2") return 0 ;; esac
  done
  return 1
}
pid_is_ours() { # pid_is_ours <pid>: this app's run.sh/inside.sh only
  is_uint "${1:-}" || return 1
  kill -0 "$1" 2>/dev/null || return 1
  local cmd="" tok
  cmd="$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null || true)"
  [ -z "$cmd" ] && return 1
  for tok in $cmd; do
    case "$tok" in
      */.opencode-apk/run.sh|/root/.opencode-apk/inside.sh|*/.opencode-apk/inside.sh)
        return 0 ;;
    esac
    # Same invocation path as this process (source-tree / test runs).
    case "${0:-}" in */*) [ "$tok" = "$0" ] && return 0 ;; esac
  done
  return 1
}
# mkdir is atomic on POSIX: used as a lock so double-launches, double
# daemons and overlapping snapshots cannot race each other. A lock whose
# owner PID is dead (signal 9) is stolen automatically.
lock_acquire() { # lock_acquire <name> -> 0 acquired, 1 held by a live process
  local dir="$STATE/.lock-${1:-}" pid="" start="" age=0 now mtime tries=0
  local cmd="" tok="" curstart="" alive=0 strict=0 me="$BASHPID"
  [ -n "${1:-}" ] || return 1
  while [ "$tries" -lt 6 ]; do
    tries=$((tries + 1))
    if mkdir "$dir" 2>/dev/null; then
      # BASHPID, not $$: locks taken in subshells/background jobs must
      # record the process that actually holds them. A failed pid
      # write (disk full) must not leave an anonymous live lock.
      if ! printf '%s\n' "$me" > "$dir/pid" 2>/dev/null; then
        rm -rf "$dir" 2>/dev/null || true
        return 1
      fi
      curstart="$(awk '{print $22}' "/proc/$me/stat" 2>/dev/null || true)"
      [ -n "$curstart" ] && printf '%s\n' "$curstart" > "$dir/start" 2>/dev/null || true
      return 0
    fi
    pid="$(cat "$dir/pid" 2>/dev/null || true)"; pid="${pid%% *}"
    start="$(cat "$dir/start" 2>/dev/null || true)"; start="${start%% *}"
    [ "$pid" = "$me" ] && return 1
    alive=0; strict=0
    if is_uint "$pid" && kill -0 "$pid" 2>/dev/null; then
      cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
      if [ -n "$cmd" ]; then
        alive=1
        for tok in $cmd; do
          case "$tok" in
            */.opencode-apk/run.sh|/root/.opencode-apk/inside.sh|*/.opencode-apk/inside.sh)
              strict=1 ;;
          esac
          case "${0:-}" in */*) [ "$tok" = "$0" ] && strict=1 ;; esac
        done
      fi
    fi
    if [ "$alive" = "1" ]; then
      if [ -n "$start" ]; then
        # pid+starttime is a unique process identity: a recycled PID
        # with a different starttime never holds the lock.
        curstart="$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null || true)"
        [ "$curstart" = "$start" ] && return 1
      elif [ "$strict" = "1" ]; then
        # Legacy lock (inside.sh writes pid only): only this app's own
        # script paths count; a foreign .../other/run.sh does not.
        return 1
      fi
    fi
    now="$(date +%s)"; mtime="$(stat -c %Y "$dir" 2>/dev/null || echo "$now")"
    is_epoch "$mtime" || mtime="$now"
    age=$((now - mtime))
    [ "$age" -lt -60 ] && age=999999
    # Empty pid + young lock: owner may be between mkdir and pid write.
    # Wait briefly instead of failing the launch or stealing it live.
    if [ -z "$pid" ] && [ "$age" -ge 0 ] && [ "$age" -le 5 ]; then
      # Short grace only: waiting contenders must not queue up and
      # acquire the lock when the owner later releases it.
      [ "$tries" -ge 5 ] && return 1
      sleep 0.2; continue
    fi
    # Live pid but no start file yet + young lock: owner may be
    # between pid and start writes. Grace-wait, then re-read; a
    # foreign legacy lock is still stolen once the grace expires.
    if [ "$alive" = "1" ] && [ -z "$start" ] && [ "$strict" != "1" ] && \
       [ "$age" -ge 0 ] && [ "$age" -le 2 ] && [ "$tries" -lt 5 ]; then
      sleep 0.2; continue
    fi
    # Dead/recycled/foreign owner: steal by atomic rename (only one
    # stealer wins the mv), then loop to mkdir.
    if mv "$dir" "$dir.stale.$me" 2>/dev/null; then
      rm -rf "$dir.stale.$me" 2>/dev/null || true
      continue
    fi
    return 1
  done
  return 1
}
lock_release() { # only the owner may release; a stolen lock stays stolen
  local dir="$STATE/.lock-${1:-}" pid=""
  [ -n "${1:-}" ] || return 0
  pid="$(cat "$dir/pid" 2>/dev/null || true)"; pid="${pid%% *}"
  [ "$pid" = "$BASHPID" ] && rm -rf "$dir" 2>/dev/null
  return 0
}
battery_pct() {
  local f
  for f in /sys/class/power_supply/battery/capacity \
           /sys/class/power_supply/Battery/capacity; do
    [ -r "$f" ] && { cat "$f" 2>/dev/null; return 0; }
  done
  return 1
}
battery_charging() {
  local f st
  for f in /sys/class/power_supply/battery/status \
           /sys/class/power_supply/Battery/status; do
    if [ -r "$f" ]; then
      st="$(cat "$f" 2>/dev/null || true)"
      case "$st" in Charging|Full) return 0 ;; *) return 1 ;; esac
    fi
  done
  return 1
}
write_default_config() {
  atomic_write "$STATE/config.env" <<'CFG'
# OpenCode backend config
UPDATE_CHECK=1
VAULT_ENABLED=1
UI_ENABLED=1
AUTO_COMMIT=1
VAULT_AUTO_SNAPSHOT_DAYS=7
UI_REDUCED_MOTION=0
CFG
}
config_valid() { # only KEY=value / comments / blanks, no duplicate keys
  [ -f "${1:-}" ] && [ -r "$1" ] && [ -s "$1" ] || return 1
  # A grep/read failure must mean invalid, never valid (a directory or
  # unreadable file used to pass and then kill launch under set -u).
  local bad dups
  bad="$(sed '1s/^\xef\xbb\xbf//' "$1" 2>/dev/null | tr -d '\r' | \
    grep -Ev '^[[:space:]]*(#.*)?$|^[[:space:]]*[A-Z_][A-Z0-9_]*=[A-Za-z0-9_.-]*[[:space:]]*(#.*)?$|^[[:space:]]*[A-Z_][A-Z0-9_]*="[A-Za-z0-9_.-]*"[[:space:]]*(#.*)?$')" || true
  [ -z "$bad" ] || return 1
  dups="$(tr -d '\r' < "$1" 2>/dev/null | grep -E '^[[:space:]]*[A-Z_][A-Z0-9_]*=' | \
    sed 's/^[[:space:]]*//' | cut -d= -f1 | sort | uniq -d)" || true
  [ -z "$dups" ]
}
CONFIG_KEYS="UPDATE_CHECK VAULT_ENABLED UI_ENABLED AUTO_COMMIT VAULT_AUTO_SNAPSHOT_DAYS UI_REDUCED_MOTION"
# Removed in v2.3.0 with the public-IP system: old config files may
# still carry these keys; they are ignored, never an error.
REMOVED_CONFIG_KEYS="TOR_ENABLED IP_COUNTRY IP_LATENCY_MAX_MS IP_AVOID_COUNTRY TOR_LATENCY_MAX_MS IP_RENEW_ENABLED IP_RENEW_SECONDS TOR_FAIL_CLOSED"
parse_config() { # whitelist KEY=value parser: config is data, never code
  local k="" v=""
  [ -f "${1:-}" ] && [ -r "$1" ] || return 1
  while IFS='=' read -r k v || [ -n "$k" ]; do
    k="$(printf '%s' "$k" | tr -d '\r\357\273\277' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    v="$(printf '%s' "$v" | tr -d '\r' | sed 's/[[:space:]]*#.*$//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^"//;s/"$//')"
    case " $CONFIG_KEYS " in
      *" $k "*) printf -v "$k" '%s' "$v" ;;
    esac
    k=""; v=""
  done < "$1"
  return 0
}
load_config() {
  # Defaults first: a missing/unreadable/corrupt config can never leave
  # a key unset (set -u) or disable a safety check by accident.
  UPDATE_CHECK=1; VAULT_ENABLED=1; UI_ENABLED=1
  AUTO_COMMIT=1; VAULT_AUTO_SNAPSHOT_DAYS=7
  UI_REDUCED_MOTION=0
  if [ -e "$STATE/config.env" ] && [ ! -f "$STATE/config.env" ]; then
    mv "$STATE/config.env" "$STATE/config.env.bad-$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
  fi
  if [ ! -f "$STATE/config.env" ]; then
    write_default_config || true
  elif ! config_valid "$STATE/config.env"; then
    # Corrupt/hand-broken config: keep a copy, restore last good or defaults.
    cp "$STATE/config.env" "$STATE/config.env.bad-$(date +%Y%m%d%H%M%S)" 2>/dev/null || \
      mv "$STATE/config.env" "$STATE/config.env.bad-$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
    if config_valid "$STATE/config.env.bak"; then
      atomic_write "$STATE/config.env" < "$STATE/config.env.bak" || write_default_config || true
    else
      write_default_config || true
    fi
    log "Config was corrupt; restored a known-good copy (bad one kept as config.env.bad-*)."
  fi
  parse_config "$STATE/config.env" || true
  # Sanitize: accept common boolean spellings (false must mean OFF),
  # clamp numerics by length first so huge values cannot break tests.
  local v
  for v in UPDATE_CHECK VAULT_ENABLED UI_ENABLED AUTO_COMMIT; do
    case "${!v:-}" in
      0|false|False|FALSE|no|No|NO|off|Off|OFF) printf -v "$v" '%s' 0 ;;
      *) printf -v "$v" '%s' 1 ;;
    esac
  done
  for v in UI_REDUCED_MOTION; do
    case "${!v:-}" in
      1|true|True|TRUE|yes|Yes|YES|on|On|ON) printf -v "$v" '%s' 1 ;;
      *) printf -v "$v" '%s' 0 ;;
    esac
  done
  is_small_uint "${VAULT_AUTO_SNAPSHOT_DAYS:-}" || VAULT_AUTO_SNAPSHOT_DAYS=7
  [ "$VAULT_AUTO_SNAPSHOT_DAYS" -gt 365 ] && VAULT_AUTO_SNAPSHOT_DAYS=365
  # Rotating backup of the last config that loaded cleanly.
  if config_valid "$STATE/config.env" && ! cmp -s "$STATE/config.env" "$STATE/config.env.bak" 2>/dev/null; then
    atomic_write "$STATE/config.env.bak" < "$STATE/config.env" || true
  fi
  return 0
}
load_config

# ---- version / migration gate: an upgrade (or a vault restore of an
# older system) re-runs the cheap setup steps markers would suppress.
APP_VERSION_PREV="$(cat "$STATE/app-version" 2>/dev/null || echo "")"
MIGRATED=0
if [ "$APP_VERSION_PREV" != "$APP_VERSION" ]; then
  MIGRATED=1
  rm -f "$STATE/proot-login-opts"         "$STATE/host-apt-topup-at" 2>/dev/null || true
  if config_valid "$STATE/config.env"; then
    for _k in $CONFIG_KEYS; do
      grep -qE "^[[:space:]]*$_k=" "$STATE/config.env" 2>/dev/null ||         printf '%s=%s\n' "$_k" "${!_k}" >> "$STATE/config.env" 2>/dev/null || true
    done
  fi
  atomic_echo "$APP_VERSION" "$STATE/app-version" || true
  [ -n "$APP_VERSION_PREV" ] &&     log "Launcher upgraded $APP_VERSION_PREV -> $APP_VERSION; caches refreshed, data kept."
fi

MODE="auto"
case "${1:-}" in
  auto|run|update|shell|version|doctor|health|status|backup|export|clean|logs|tools|config|snapshot|vault|repair|help|disk|import|restore|verify|search-history|checkpoint-work|install-daemon|vault-snapshot-bg|web) MODE="$1"; shift ;;
  new-ip|my-ip|ip-check|ip-history|ip-renew|ip-daemon|direct) MODE="removed"; REMOVED_CMD="$1"; shift ;;
  --) MODE="run"; shift ;;
  "") MODE="auto" ;;
  *) MODE="run" ;;
esac

# Wake-lock only for long-running modes; a status/doctor call must not
# pin the CPU awake forever (there is no matching unlock by design,
# the lock protects the background tmux session). Time-boxed: a
# wedged TermuxService broadcast must never block launch.
case "$MODE" in
  auto|run|update|shell|snapshot|repair|tools|restore|import)
    if command -v termux-wake-lock >/dev/null 2>&1; then
      timeout 5 termux-wake-lock >/dev/null 2>&1 || true
    fi ;;
esac

# Launch lock scope: auto always; installer-capable modes while the
# installed marker is missing (concurrent first installs race apt /
# proot-distro / vault restore); repair/restore/import always
# (they overwrite the live system). Attaching run/shell to an
# installed system stays allowed in a second session.
LAUNCH_LOCK_HELD=0
_need_launch_lock=0
case "$MODE" in
  auto|repair|restore|import) _need_launch_lock=1 ;;
  run|update|shell|tools|snapshot)
    [ -f "$STATE/installed" ] || _need_launch_lock=1 ;;
esac
if [ "$_need_launch_lock" = "1" ]; then
  if ! lock_acquire launch; then
    echo "OpenCode setup/launch is already running in another session."
    echo "Switch to that session, or run: opencode | linux | opencode-status"
    if [ "$MODE" = "auto" ]; then sleep 3; exit 0; fi
    exit 1
  fi
  LAUNCH_LOCK_HELD=1
  trap 'printf "\033[?25h\033[?1049l"; _rp="$(cat "$STATE/running.pid" 2>/dev/null || true)"; [ "$_rp" = "$$" ] && rm -f "$STATE/running.pid"; rm -f "$STATE/.prev-killed"; lock_release launch' EXIT
fi
if [ "$MODE" = "auto" ]; then
  if [ -f "$STATE/running.pid" ]; then
    oldpid="$(cat "$STATE/running.pid" 2>/dev/null || true)"
    if is_uint "$oldpid" && [ "$oldpid" != "$$" ] && ! kill -0 "$oldpid" 2>/dev/null; then
      echo "Previous session was killed by Android (signal 9). Resuming install/launch..."
      # Only then is a recovery checkpoint of leftover work needed.
      : > "$STATE/.prev-killed" 2>/dev/null || true
    fi
  fi
  atomic_echo "$$" "$STATE/running.pid" || true
fi

APT_OPTS=(-o Acquire::Retries=3
          -o Acquire::http::Timeout=30
          -o Acquire::https::Timeout=30
          -o Acquire::Queue-Mode=access
          -o Acquire::http::Pipeline-Depth=0
          -o Dpkg::Options::="--force-confold"
          -o DPkg::Lock::Timeout=180)

# One-time cleanup of the removed public-IP system (v2.3.0): kill a
# still-running legacy daemon/Tor from a previous version (verified
# by pid file + process identity, never a guessed pid) and drop its
# state files so nothing can resurrect a proxy route. Cheap no-op
# once clean, so it is safe on every launch.
cleanup_legacy_ip_system() {
  local pid=""
  if [ -f "$STATE/ip-daemon.pid" ]; then
    pid="$(cat "$STATE/ip-daemon.pid" 2>/dev/null || true)"; pid="${pid%% *}"
    if is_uint "$pid" && [ "$pid" != "$BASHPID" ] && pid_is_ours "$pid"; then
      kill_tree "$pid"
      log "Stopped legacy IP daemon from previous version (pid $pid)."
    fi
  fi
  if [ -f "$STATE/tor.pid" ]; then
    pid="$(cat "$STATE/tor.pid" 2>/dev/null || true)"; pid="${pid%% *}"
    if is_uint "$pid" && pid_is "$pid" "tor"; then
      kill "$pid" 2>/dev/null || true
      log "Stopped legacy Tor from previous version (pid $pid)."
    fi
  fi
  rm -rf "$STATE/.lock-ip-daemon" "$STATE/tor-data" 2>/dev/null || true
  rm -f "$STATE/ip-daemon.pid" "$STATE/tor.pid" "$STATE/proxy.env" \
        "$STATE/torrc" "$STATE/bridges.txt" "$STATE/ip-history.log" \
        "$STATE/ip-daemon.log" "$STATE/ip-hunting" \
        "$STATE/ip-next-renew" "$STATE/last-exit-ip" \
        "$STATE/ip-cache" "$STATE/tor-fail-at" 2>/dev/null || true
  return 0
}

banner() {
  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    printf '\n  \033[38;2;250;250;250m◆\033[0m \033[1mOpenCode Web\033[0m \033[38;2;161;161;161m· official web UI · direct connection\033[0m\n'
    printf '  \033[38;2;161;161;161mDebian Linux · ~/opencodefiles · tmux session\033[0m\n\n'
  else
    printf '\n  OpenCode Web · official web UI · direct connection\n'
    printf '  Debian Linux · ~/opencodefiles · tmux session\n\n'
  fi
}

retry() {
  local n=1
  until "$@"; do
    if [ "$n" -ge 3 ]; then return 1; fi
    n=$((n+1))
    echo "Retrying ($n/3) in 5s... check your internet connection."
    sleep 5
  done
}

fix_mirror() {
  # Pre-select the default (Cloudflare) mirror on first install: no
  # mirror testing, ever. Once installed, respect a mirror the user
  # chose themselves (reverting it every launch breaks filtered nets).
  mkdir -p "$PREFIX/etc/termux" "$PREFIX/etc/apt" 2>/dev/null || true
  if [ ! -d "$PREFIX/etc/termux/chosen_mirrors" ]; then
    ln -sf "$PREFIX/etc/termux/mirrors/default" "$PREFIX/etc/termux/chosen_mirrors" 2>/dev/null || true
  fi
  if [ -f "$STATE/installed" ] && [ -s "$PREFIX/etc/apt/sources.list" ] && \
     [ "${OPENCODE_FORCE_MIRROR:-0}" != "1" ]; then
    return 0
  fi
  if ! grep -qs '^deb https://packages-cf.termux.dev/apt/termux-main' "$PREFIX/etc/apt/sources.list"; then
    # Keep the user's original sources once; never silently destroy them.
    [ -f "$PREFIX/etc/apt/sources.list" ] && [ ! -f "$STATE/sources.list.orig" ] && \
      cp "$PREFIX/etc/apt/sources.list" "$STATE/sources.list.orig" 2>/dev/null || true
    printf 'deb https://packages-cf.termux.dev/apt/termux-main/ stable main\n' \
      > "$PREFIX/etc/apt/sources.list" 2>/dev/null || true
  fi
}

repair_dpkg() {
  # Clean up after a signal-9 kill mid-install.
  # Never delete dpkg/apt lock files: flock is released by the kernel
  # when a killed process dies, and deleting a live lock corrupts state.
  # Time-boxed: a hung mirror/dpkg must never hang launch forever.
  if [ -n "$(dpkg --audit 2>/dev/null)" ]; then
    echo "==> Repairing interrupted package install..."
    timeout 180 dpkg --configure -a || true
    timeout 300 apt-get "${APT_OPTS[@]}" install -f -y || true
  fi
}


# ---------------- Modern terminal installer UI ----------------
VAULT="${OPENCODE_VAULT:-/sdcard/.opencode-cli}"
FILES_ROOT="${OPENCODE_FILES_ROOT:-/data/data/com.termux/files}"
case "$VAULT" in /*) ;; *) VAULT="/sdcard/.opencode-cli" ;; esac
[ "$VAULT" = "/" ] && VAULT="/sdcard/.opencode-cli"
case "$FILES_ROOT" in /*) ;; *) FILES_ROOT="/data/data/com.termux/files" ;; esac
[ "$FILES_ROOT" = "/" ] && FILES_ROOT="/data/data/com.termux/files"
UI_PCT=0
UI_STAGE=""
UI_START=0
C_RST=$'\033[0m'; C_B=$'\033[1m'; C_DIM=$'\033[2m'
C_GRN=$'\033[32m'; C_CYN=$'\033[36m'; C_YEL=$'\033[33m'; C_RED=$'\033[31m'

ui_width() {
  local w
  w="$(stty size 2>/dev/null | awk '{print $2}')"
  [ -z "$w" ] && w="${COLUMNS:-60}"
  [ "$w" -gt 74 ] && w=74
  [ "$w" -lt 40 ] && w=40
  echo "$w"
}


# ---------------- Design system (v2.3.0) ----------------
# One modern truecolor language for EVERY user-facing surface:
# white accent, soft dim, semantic green/amber/red. No raw logs,
# no timestamps, no bare echo dumps on screen -- cards, rows and a
# result summary instead. NO_COLOR / non-tty / UI_ENABLED=0 gives a
# clean plain-text version of the same layout (phone-portrait first:
# everything truncates to ui_width).
ui_color() { [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${UI_ENABLED:-1}" != "0" ]; }
if ui_color; then
  UI_ACC=$'\033[38;2;250;250;250m'; UI_DIM=$'\033[38;2;161;161;161m'
  UI_TXT=$'\033[38;2;237;237;237m'; UI_GRN=$'\033[38;2;74;222;128m'
  UI_AMB=$'\033[38;2;251;191;36m';  UI_RED=$'\033[38;2;248;113;113m'
  UI_CYN=$'\033[38;2;161;161;161m'; UI_BLD=$'\033[1m'; UI_OFF=$'\033[0m'
else
  UI_ACC=""; UI_DIM=""; UI_TXT=""; UI_GRN=""; UI_AMB=""; UI_RED=""
  UI_CYN=""; UI_BLD=""; UI_OFF=""
fi
ui_trunc() { # <text> [max] : clip to terminal width, ellipsis if cut
  local t="$1" m="${2:-$(ui_width)}"
  m=$((m - 4)); [ "$m" -lt 20 ] && m=20
  if [ "${#t}" -gt "$m" ]; then printf '%s…' "${t:0:$((m - 1))}"; else printf '%s' "$t"; fi
}
ui_title() { # <title> [subtitle]
  printf '\n  %s◆%s %s%sOpenCode%s %s·%s %s%s%s\n' \
    "$UI_ACC" "$UI_OFF" "$UI_BLD" "$UI_TXT" "$UI_OFF" \
    "$UI_DIM" "$UI_OFF" "$UI_BLD" "$(ui_trunc "$1" 40)" "$UI_OFF"
  [ -n "${2:-}" ] && printf '  %s%s%s\n' "$UI_DIM" "$(ui_trunc "$2")" "$UI_OFF"
  printf '\n'
}
ui_card() { ui_title "$@"; }
ui_kv() { # <label> <value> : aligned key/value row
  printf '  %s%-17s%s %s%s%s\n' "$UI_DIM" "$1" "$UI_OFF" \
    "$UI_TXT" "$(ui_trunc "${2:-—}" $(( $(ui_width) - 20 )))" "$UI_OFF"
}
ui_row() { # <icon> <text> [color]
  printf '  %s%s%s %s%s%s\n' "${3:-$UI_ACC}" "$1" "$UI_OFF" \
    "$UI_TXT" "$(ui_trunc "$2")" "$UI_OFF"
}
ui_ok()   { ui_row "✓" "$1" "$UI_GRN"; }
ui_warn() { ui_row "!" "$1" "$UI_AMB"; }
ui_info() { ui_row "·" "$1" "$UI_DIM"; }
ui_err() { # <message> [fix-hint]
  ui_row "✗" "$1" "$UI_RED"
  [ -n "${2:-}" ] && printf '    %s%s%s\n' "$UI_DIM" "$(ui_trunc "$2")" "$UI_OFF"
  printf '    %sDetails: opencode-logs%s\n' "$UI_DIM" "$UI_OFF"
}
ui_hint() { printf '\n  %s%s%s\n' "$UI_DIM" "$(ui_trunc "$1")" "$UI_OFF"; }
ui_bar() { # <pct 0..100> [label]
  local pct="${1:-0}" w filled i
  is_uint "$pct" || pct=0; [ "$pct" -gt 100 ] && pct=100
  w=$(( $(ui_width) - 14 )); [ "$w" -lt 10 ] && w=10
  filled=$((w * pct / 100))
  printf '  %s' "$UI_ACC"
  for i in $(seq 1 "$w"); do
    if [ "$i" -le "$filled" ]; then printf '━'; else printf '%s━%s' "$UI_DIM" "$UI_ACC"; fi
  done
  printf '%s %s%%%s%s\n' "$UI_OFF" "$pct" "${2:+ · }" "${2:-}"
}
# Run a command behind a spinner; its output goes to backend.log,
# the screen shows only spinner -> result line. Non-tty: quiet run.
ui_spinner_run() { # <label> <cmd...>
  local label="$1"; shift
  local start rc pid frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏') i=0
  start="$(date +%s)"
  if ui_color; then
    "$@" >> "$STATE/backend.log" 2>&1 & pid=$!
    printf '\033[?25l'
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r  %s%s%s %s%s%s %s%ss%s\033[K' "$UI_ACC" "${frames[$i]}" "$UI_OFF" \
        "$UI_TXT" "$(ui_trunc "$label" 44)" "$UI_OFF" \
        "$UI_DIM" "$(( $(date +%s) - start ))" "$UI_OFF"
      if [ "${UI_REDUCED_MOTION:-0}" = "1" ]; then sleep 0.5
      else i=$(( (i + 1) % 10 )); sleep 0.12; fi
    done
    wait "$pid"; rc=$?
    printf '\r\033[K\033[?25h'
  else
    "$@" >> "$STATE/backend.log" 2>&1; rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    ui_ok "$label · $(ui_fmt_time $(( $(date +%s) - start )))"
  else
    ui_err "$label failed (exit $rc)" "Reopen the app to resume, or run opencode-repair."
  fi
  return "$rc"
}
# Pretty log viewer: colored level dots, timestamps dimmed to HH:MM,
# optional filter word. Never a raw dump.
ui_pretty_log() { # <file> [lines] [filter]
  local f="$1" n="${2:-40}" filter="${3:-}" line ts msg dot col
  [ -f "$f" ] || { ui_info "No logs yet."; return 0; }
  local src
  if [ -n "$filter" ]; then src="$(grep -i -F -- "$filter" "$f" 2>/dev/null | tail -n "$n")"
  else src="$(tail -n "$n" "$f" 2>/dev/null)"; fi
  [ -n "$src" ] || { ui_info "Nothing matching${filter:+ '$filter'}."; return 0; }
  printf '%s\n' "$src" | while IFS= read -r line; do
    ts=""; msg="$line"
    case "$line" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\ [0-9][0-9]:[0-9][0-9]:[0-9][0-9]\ *)
        ts="${line:11:5}"; msg="${line:20}" ;;
    esac
    case "$msg" in
      *ERROR*|*error*|*failed*|*FAILED*|*✗*) dot="✗"; col="$UI_RED" ;;
      *WARNING*|*Warning*|*warn*)            dot="!"; col="$UI_AMB" ;;
      *✓*|*complete*|*OK*) dot="✓"; col="$UI_GRN" ;;
      *)                                     dot="·"; col="$UI_DIM" ;;
    esac
    printf '  %s%s%s %s%s%s %s%s%s\n' "$col" "$dot" "$UI_OFF" \
      "$UI_DIM" "$ts" "$UI_OFF" "$UI_TXT" "$(ui_trunc "$msg" $(( $(ui_width) - 12 )))" "$UI_OFF"
  done
}

UI_STAGES=()
UI_STAGE_STATE=()
UI_STAGE_SECS=()
UI_ACTIVE=-1
UI_SUB=""
UI_PROGRESS_LINE=""
UI_PROG_PREV_DONE=""
UI_PROG_PREV_AT=0
UI_PROG_SPEED=""
UI_FRAME=0
UI_PCT10=0
UI_ALT=0

ui_register_stages() {
  UI_STAGES=("$@")
  UI_STAGE_STATE=(); UI_STAGE_SECS=()
  local i
  for i in "${!UI_STAGES[@]}"; do
    UI_STAGE_STATE[$i]="pending"; UI_STAGE_SECS[$i]=""
  done
}

# Fractional truecolor gradient bar (1/8-cell resolution, shimmer sweep).
# $1 = percent x10 (0..1000)
ui_gradient_bar() {
  local pct10="$1" w bar_w eighths full part i
  if ! ui_color; then printf '  %d%%' $((pct10 / 10)); return 0; fi
  w="$(ui_width)"; bar_w=$((w - 18))
  eighths=$((bar_w * 8 * pct10 / 1000))
  full=$((eighths / 8)); part=$((eighths % 8))
  local partials=('' '▏' '▎' '▍' '▌' '▋' '▊' '▉')
  printf '  \033[38;2;250;250;250m'
  for i in $(seq 1 "$bar_w"); do
    if [ "$i" -le "$full" ]; then printf '━'
    elif [ "$i" -eq $((full + 1)) ] && [ "$part" -gt 0 ]; then printf '%s' "${partials[$part]}"
    else printf '\033[38;2;38;38;38m━\033[38;2;250;250;250m'; fi
  done
  printf '%s  %d%%' "$C_RST" $((pct10 / 10))
}

ui_fmt_time() {
  local s="$1"
  if [ "$s" -ge 60 ]; then printf '%dm %02ds' $((s / 60)) $((s % 60));
  else printf '%ds' "$s"; fi
}

ui_stage_label() { # display label; state keys stay stable for resume
  case "$1" in
    "Storage + hidden vault") echo "Storage" ;;
    "Termux packages") echo "Base packages" ;;
    "Debian Linux download") echo "Debian" ;;
    "Official OpenCode Web (latest)") echo "OpenCode" ;;
    "Project ~/opencodefiles") echo "Workspace" ;;
    "Hidden vault snapshot") echo "Backup" ;;
    *) echo "$1" ;;
  esac
}

ui_dashboard() {
  local pct10="$1" w i elapsed eta="--" done_count=0 accent dim
  w="$(ui_width)"
  accent=$'\033[38;2;250;250;250m'; dim=$'\033[38;2;115;115;115m'
  elapsed=$(( $(date +%s) - UI_START ))
  if [ "$pct10" -gt 20 ] && [ "$pct10" -lt 1000 ]; then
    eta="$(ui_fmt_time $(( elapsed * (1000 - pct10) / pct10 )))"
  elif [ "$pct10" -ge 1000 ]; then
    eta="done"
  fi
  for i in "${!UI_STAGES[@]}"; do
    [ "${UI_STAGE_STATE[$i]:-}" = "done" ] && done_count=$((done_count + 1))
  done
  if ! ui_color; then
    # Plain mode: no escapes, no clear-screen (NO_COLOR/non-tty).
    printf '\n  OpenCode v%s — one-time setup\n' "$APP_VERSION"
    for i in "${!UI_STAGES[@]}"; do
      printf '  [%s] %s\n' "${UI_STAGE_STATE[$i]:-pending}" "$(ui_stage_label "${UI_STAGES[$i]}")"
    done
    ui_gradient_bar "$pct10"
    printf '\n  %s elapsed · step %d/%d\n' "$(ui_fmt_time "$elapsed")" "$done_count" "${#UI_STAGES[@]}"
    [ -n "$UI_SUB" ] && printf '  %s\n' "$(ui_trunc "$UI_SUB")"
    [ -n "$UI_PROGRESS_LINE" ] && printf '  %s\n' "$UI_PROGRESS_LINE"
    return 0
  fi
  printf '\033[?2026h\033[H\033[J'
  printf '\n  %s◆%s %sOpenCode%s %sv%s%s\n' "$accent" "$C_RST" "$C_B" "$C_RST" "$dim" "$APP_VERSION" "$C_RST"
  printf '  %sOne-time setup · your coding agent, on your phone%s\n\n' "$dim" "$C_RST"
  for i in "${!UI_STAGES[@]}"; do
    case "${UI_STAGE_STATE[$i]:-pending}" in
      done)   printf '  %s✓%s  %s%s%s  %s%s%s\n' "$accent" "$C_RST" "$dim" "$(ui_stage_label "${UI_STAGES[$i]}")" "$C_RST" "$dim" "${UI_STAGE_SECS[$i]}" "$C_RST" ;;
      active) printf '  %s%s%s  %s\n' "$accent" "${UI_SPIN:-⠋}" "$C_RST" "$(ui_stage_label "${UI_STAGES[$i]}")" ;;
      failed) printf '  %s✗%s  %s\n' "$C_RED" "$C_RST" "$(ui_stage_label "${UI_STAGES[$i]}")" ;;
      *)      printf '  %s·  %s%s\n' "$dim" "$(ui_stage_label "${UI_STAGES[$i]}")" "$C_RST" ;;
    esac
  done
  printf '\n'
  ui_gradient_bar "$pct10"
  printf '\n  %s%s elapsed · %s left · step %d/%d%s\n' "$dim" "$(ui_fmt_time "$elapsed")" "$eta" "$done_count" "${#UI_STAGES[@]}" "$C_RST"
  if [ -n "$UI_SUB" ]; then
    case "$UI_SUB" in
      Saved:*) printf '  %s✓ %s%s\n' "$UI_GRN" "$(ui_trunc "${UI_SUB#Saved: }")" "$C_RST" ;;
      *) printf '  %s%s%s\n' "$dim" "$(ui_trunc "$UI_SUB")" "$C_RST" ;;
    esac
  fi
  if [ -n "$UI_PROGRESS_LINE" ]; then
    printf '  %s↓ %s%s\n' "$accent" "$UI_PROGRESS_LINE" "$C_RST"
  fi
  printf '\n  %sSafe to close the app — setup continues in background.%s\n' "$dim" "$C_RST"
  printf '  %sCtrl+C only closes this screen.%s\n' "$dim" "$C_RST"
  printf '\033[?2026l'
}

ui_enter() {
  # Alternate screen buffer + hide cursor; restore on any exit path.
  printf '\033[?1049h\033[?25l'
  UI_ALT=1
  trap 'ui_leave; echo; echo "Screen closed. Setup continues in background; reopen to watch."; exit 130' INT TERM
}

ui_leave() {
  if [ "$UI_ALT" = "1" ]; then
    printf '\033[?25h\033[?1049l'
    UI_ALT=0
  else
    printf '\033[?25h'
  fi
  trap - INT TERM
}

ui_header() {
  UI_START="$(date +%s)"
  UI_PCT=0; UI_PCT10=0; UI_FRAME=0
  if [ -t 1 ] && [ "${UI_ENABLED:-1}" = "1" ] && [ -z "${NO_COLOR:-}" ]; then
    ui_enter
  fi
  ui_dashboard 0
}

ui_done_cursor() { ui_leave; }

ui_success_screen() {
  local total dim accent
  dim=$'\033[38;2;115;115;115m'; accent=$'\033[38;2;250;250;250m'
  total="$(ui_fmt_time $(( $(date +%s) - UI_START )))"
  ui_leave
  printf '\n  %s✓%s  %sSetup complete%s  %s(%s)%s\n' "$accent" "$C_RST" "$C_B" "$C_RST" "$dim" "$total" "$C_RST"
  printf '  %sDebian + official OpenCode · ~/opencodefiles%s\n' "$dim" "$C_RST"
  printf '  %sHidden vault saved · direct connection%s\n\n' "$dim" "$C_RST"
}

ui_substatus() {
  local logf="$STATE/install.log" line
  line="$(tail -n 40 "$logf" 2>/dev/null | tr '\r' '\n' | \
    grep -E '@@PROGRESS|Saved:|Saving checkpoint|Trying apt mirror|apt mirror OK|Downloading|Need to get|Get:|Setting up|Unpacking|Bootstrapped|%|Selecting|Preparing|Hit:|Installing|downloaded' | tail -1)"
  case "$line" in
    @@PROGRESS*)
      # The size/speed line below carries the numbers; the substatus
      # shows just the human label so the stage never looks dead.
      UI_SUB="$(printf '%s' "$line" | cut -d' ' -f4-)" ;;
    Saved:*|Saving\ checkpoint*|Trying\ apt\ mirror*|apt\ mirror\ OK*|Downloading*)
      UI_SUB="$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')" ;;
    Get:*|Hit:*|Need\ to\ get*) UI_SUB="Downloading packages…" ;;
    Unpacking*|Selecting*|Preparing*) UI_SUB="Unpacking packages…" ;;
    Setting\ up*) UI_SUB="Configuring packages…" ;;
    Bootstrapped*) UI_SUB="Debian ready" ;;
    *%*) UI_SUB="Working…" ;;
    *) UI_SUB="" ;;
  esac
}

# Parse the last "@@PROGRESS done_mb total_mb label" line from
# install.log (emitted by inside.sh apt/OpenCode downloads and by
# run.sh Debian/Termux downloads) into a dashboard size/speed line:
# "45.2 / 120 MB · 1.3 MB/s", or "45.2 MB downloaded" if total unknown.
ui_progress_parse() {
  local logf="$STATE/install.log" line done_mb total_mb now
  line="$(tail -n 80 "$logf" 2>/dev/null | grep '^@@PROGRESS ' | tail -1)"
  if [ -z "$line" ]; then UI_PROGRESS_LINE=""; return 0; fi
  done_mb="$(printf '%s' "$line" | awk '{print $2}')"
  total_mb="$(printf '%s' "$line" | awk '{print $3}')"
  case "$done_mb" in ''|*[!0-9.]*|*.*.*) UI_PROGRESS_LINE=""; return 0 ;; esac
  case "$total_mb" in ''|*[!0-9.]*|*.*.*) total_mb=0 ;; esac
  now="$(date +%s)"
  local speed="$UI_PROG_SPEED"
  if [ -n "$UI_PROG_PREV_DONE" ] && [ "$now" -gt "$UI_PROG_PREV_AT" ]; then
    speed="$(awk -v d="$done_mb" -v pd="$UI_PROG_PREV_DONE" \
      -v dt="$((now - UI_PROG_PREV_AT))" \
      'BEGIN{ if (d>=pd && dt>0) printf "%.1f", (d-pd)/dt }')"
    # Only advance the sample once a second has passed, so the
    # 0.25s viewer poll does not flatten the speed to noise.
    UI_PROG_PREV_DONE="$done_mb"; UI_PROG_PREV_AT="$now"; UI_PROG_SPEED="$speed"
  elif [ -z "$UI_PROG_PREV_DONE" ]; then
    UI_PROG_PREV_DONE="$done_mb"; UI_PROG_PREV_AT="$now"
  fi
  # A new stage restarts done_mb near 0: reset the speed sample.
  if [ -n "$UI_PROG_PREV_DONE" ]; then
    awk -v d="$done_mb" -v pd="$UI_PROG_PREV_DONE" 'BEGIN{exit !(d<pd)}' && \
      { UI_PROG_PREV_DONE="$done_mb"; UI_PROG_PREV_AT="$now"; speed=""; UI_PROG_SPEED=""; }
  fi
  if awk -v t="$total_mb" 'BEGIN{exit !(t>0)}'; then
    UI_PROGRESS_LINE="$(printf '%s / %s MB' "$done_mb" "$total_mb")"
  else
    UI_PROGRESS_LINE="$(printf '%s MB downloaded' "$done_mb")"
  fi
  if [ -n "$speed" ] && awk -v v="$speed" 'BEGIN{exit !(v>0)}'; then
    UI_PROGRESS_LINE="$UI_PROGRESS_LINE · $speed MB/s"
  fi
}

# run_ui <target_pct> <label> <cmd...>
# Stage-failure output: the real error line(s) first (a tail of
# "Setting up ..." lines hid the dpkg-lock error on device), then
# the last log lines for context.
show_failure_tail() { # <logfile>
  local logf="$1" errs=""
  errs="$(grep -aiE 'error|failed|lock|E:|unable|cannot|not found|exit code' \
    "$logf" 2>/dev/null | tail -n 8)"
  if [ -n "$errs" ]; then
    echo "  Error lines:"
    printf '%s\n' "$errs" | sed 's/^/    /'
  fi
  echo "  Last log lines:"
  tail -n 15 "$logf" 2>/dev/null | sed 's/^/    /'
}

run_ui() {
  local target="$1" label="$2"; shift 2
  local logf="$STATE/install.log" pid i=0 rc idx=-1 j start target10 step
  local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  for j in "${!UI_STAGES[@]}"; do
    if [ "${UI_STAGES[$j]}" = "$label" ]; then idx="$j"; break; fi
  done
  if [ "$idx" -lt 0 ]; then
    UI_STAGES+=("$label"); UI_STAGE_STATE+=("pending"); UI_STAGE_SECS+=("")
    idx=$((${#UI_STAGES[@]} - 1))
  fi
  UI_STAGE_STATE[$idx]="active"; UI_ACTIVE="$idx"
  start="$(date +%s)"
  : >> "$logf"
  echo "=== $label :: $* ===" >> "$logf"
  "$@" >> "$logf" 2>&1 &
  pid=$!
  target10=$((target * 10))
  while kill -0 "$pid" 2>/dev/null; do
    # Ease-out approach toward (target - 2%) for smooth fractional motion.
    if [ "$UI_PCT10" -lt $((target10 - 20)) ]; then
      step=$(( (target10 - 20 - UI_PCT10) / 14 + 1 ))
      UI_PCT10=$((UI_PCT10 + step))
    fi
    i=$(( (i + 1) % 10 )); UI_SPIN="${frames[$i]}"
    UI_FRAME=$((UI_FRAME + 1))
    ui_substatus
    ui_progress_parse
    ui_dashboard "$UI_PCT10"
    sleep 0.25
  done
  wait "$pid"; rc=$?
  UI_SUB=""; UI_PROGRESS_LINE=""; UI_PROG_PREV_DONE=""
  UI_STAGE_SECS[$idx]="$(ui_fmt_time $(( $(date +%s) - start )))"
  if [ "$rc" -eq 0 ]; then
    UI_STAGE_STATE[$idx]="done"; UI_PCT="$target"; UI_PCT10="$target10"
    ui_dashboard "$UI_PCT10"
  else
    UI_STAGE_STATE[$idx]="failed"
    ui_dashboard "$UI_PCT10"
    ui_leave
    echo
    echo "  ${C_RED}✗ Stage failed:${C_RST} $label (exit $rc)"
    show_failure_tail "$logf"
    echo
    echo "  Full log: ~/.opencode-apk/install.log"
    echo "  Reopen the app; setup resumes automatically."
  fi
  return "$rc"
}

# ---------------- Hidden vault (survives uninstall) ----------------
vault_writable() {
  [ "${VAULT_ENABLED:-1}" = "1" ] || return 1
  # Cache a positive verdict per process (the .write-test probe on
  # FUSE /sdcard is slow and racy); never cache a negative, so the
  # storage-permission wait can still notice a grant.
  [ "${VAULT_WRITABLE_OK:-0}" = "1" ] && return 0
  mkdir -p "$VAULT" 2>/dev/null || return 1
  [ -f "$VAULT/.nomedia" ] || : > "$VAULT/.nomedia" 2>/dev/null || true
  if ( : > "$VAULT/.write-test.$BASHPID" ) 2>/dev/null; then
    rm -f "$VAULT/.write-test.$BASHPID"
    VAULT_WRITABLE_OK=1
    return 0
  fi
  return 1
}

ensure_storage() {
  if vault_writable; then
    return 0
  fi
  echo "  ${C_YEL}!${C_RST} Storage permission is needed for the hidden vault"
  echo "    (/sdcard/.opencode-cli) so reinstalling never resets your setup."
  echo "    Allow it in the Android prompt/settings, then come back here."
  timeout 10 termux-setup-storage >/dev/null 2>&1 || true
  local i
  for i in $(seq 1 15); do
    if vault_writable; then
      echo "  ${C_GRN}✓${C_RST} Storage allowed. Hidden vault ready."
      return 0
    fi
    sleep 2
  done
  echo "  ${C_YEL}!${C_RST} No storage permission; continuing without vault."
  echo "    (Install still works. Grant storage later, then run: opencode-snapshot)"
  return 1
}

vault_snapshot() {
  vault_writable || return 1
  # Never two snapshots at once (weekly background + manual used to share
  # the same temp file and corrupt each other).
  if ! lock_acquire snapshot; then
    log "Vault snapshot already running; skipping duplicate."
    return 0
  fi
  local tmp="$VAULT/system.tar.gz.tmp.$BASHPID" final="$VAULT/system.tar.gz" rc=1
  # Disk guard: never start a multi-GB snapshot that cannot finish, and
  # never destroy the good snapshot trying.
  local need_kb=1048576 avail_kb est_kb
  if [ -f "$final" ]; then
    need_kb=$(( $(stat -c%s "$final" 2>/dev/null || echo 1073741824) / 1024 * 13 / 10 ))
  else
    est_kb="$(timeout 60 du -sk "$FILES_ROOT/usr" "$FILES_ROOT/home" 2>/dev/null | \
      awk '{s+=$1} END{print int(s/3)}')"
    is_uint "$est_kb" && [ "$est_kb" -gt "$need_kb" ] && need_kb="$est_kb"
  fi
  avail_kb="$(free_kb "$VAULT")"
  if is_uint "$avail_kb" && [ "$avail_kb" -lt "$need_kb" ]; then
    log "Vault snapshot skipped: not enough free space on internal storage."
    lock_release snapshot
    return 1
  fi
  rm -f "$VAULT"/system.tar.gz.tmp.* 2>/dev/null || true
  # Credential paths are NEVER copied to shared storage: the vault is
  # plaintext on /sdcard, readable by any app with storage access.
  # Restore of older vaults that still contain them keeps working.
  if GZIP=-1 nice -n 10 tar -czf "$tmp" \
    --exclude='usr/var/cache/apt' \
    --exclude='home/.cache' \
    --exclude='home/.npm' \
    --exclude='home/.ssh' \
    --exclude='home/.gnupg' \
    --exclude='home/.aws' \
    --exclude='home/.kube' \
    --exclude='home/.docker' \
    --exclude='home/.npmrc' \
    --exclude='home/.netrc' \
    --exclude='home/.pypirc' \
    --exclude='home/.git-credentials' \
    --exclude='home/.envrc' \
    --exclude='home/.local/share/opencode/auth.json' \
    --exclude='home/.local/share/opencode/auth.json*' \
    --exclude='*/auth.json' \
    --exclude='*/auth.json*' \
    --exclude='auth.json*' \
    --exclude='home/.opencode-apk/state.json' \
    --exclude='home/.opencode-apk/proot-login-opts' \
    --exclude='home/.opencode-apk/install.log' \
    --exclude='home/.opencode-apk/config.env.bad-*' \
    --exclude='home/.opencode-apk/auth.json*' \
    --exclude='home/.opencode-apk/*.bak' \
    --exclude='home/.opencode-apk/*.jsonc.bak' \
    --exclude='home/.opencode-apk/opencode.json.bak' \
    --exclude='home/.opencode-apk/opencode.jsonc.bak' \
    --exclude='home/.opencode-apk/global-opencode.json.bak' \
    --exclude='home/.opencode-apk/global-opencode.jsonc.bak' \
    --exclude='*.jsonc.bak' \
    --exclude='home/.opencode-apk/running.pid' \
    --exclude='home/.opencode-apk/direct-ok' \
    --exclude='home/.opencode-apk/web-password' \
    --exclude='home/.opencode-apk/web-pair-url' \
    --exclude='home/.opencode-apk/web-ready' \
    --exclude='home/.opencode-apk/web-url' \
    --exclude='home/.opencode-apk/web-server.pid' \
    --exclude='home/.opencode-apk/web-repair-request' \
    --exclude='home/.opencode-apk/web-repair-last' \
    --exclude='home/.opencode-apk/web.log' \
    --exclude='home/.opencode-apk/web-server.log' \
    --exclude='home/.config/opencode/service.json' \
    --exclude='home/.local/state/opencode/service.json' \
    --exclude='*/service.json' \
    --exclude='*/web-password' \
    --exclude='web-password' \
    --exclude='*/web-pair-url' \
    --exclude='web-pair-url' \
    --exclude='home/.opencode-apk/run.sh' \
    --exclude='home/.opencode-apk/inside.sh' \
    --exclude='home/.opencode-apk/.lock-*' \
    --exclude='home/.opencode-apk/*.tmp.*' \
    --exclude='home/.opencode-apk/crash-count' \
    --exclude='home/.opencode-apk/backend.log' \
    --exclude='home/.opencode-apk/history-archive' \
    --exclude='home/.opencode-apk/opencode-prev' \
    --exclude='home/.opencode-apk/debian-rootfs.tar.xz' \
    --exclude='home/opencodefiles/node_modules' \
    --exclude='*/node_modules' \
    --exclude='home/opencodefiles/.env' \
    --exclude='home/opencodefiles/.env.*' \
    --exclude='*/.env' \
    --exclude='*/.env.*' \
    --exclude='*.pem' \
    --exclude='*.key' \
    --exclude='*.p12' \
    --exclude='*.pfx' \
    --exclude='*.jks' \
    --exclude='*/.npmrc' \
    --exclude='*/.netrc' \
    --exclude='*/.git-credentials' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.npm' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.ssh' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.gnupg' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.aws' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.npmrc' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.netrc' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.git-credentials' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.local/share/opencode/auth.json' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.local/share/opencode/auth.json*' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.opencode-apk/auth.json*' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.opencode-apk/*.bak' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.opencode-apk/*.jsonc.bak' \
    --exclude='usr/var/lib/proot-distro/installed-rootfs/debian/root/.local/share/opencode/auth.json*' \
    --exclude='usr/var/lib/proot-distro/installed-rootfs/debian/root/.opencode-apk/auth.json*' \
    --exclude='usr/var/lib/proot-distro/installed-rootfs/debian/root/.opencode-apk/*.bak' \
    --exclude='usr/var/lib/proot-distro/installed-rootfs/debian/root/.opencode-apk/*.jsonc.bak' \
    --exclude='home/session-history.log' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/var/cache/apt' \
    --exclude='usr/var/lib/proot-distro/containers/debian/rootfs/root/.cache' \
    -C "$FILES_ROOT" usr home 2>/dev/null; then
    # Verify the archive BEFORE it replaces the known-good snapshot.
    if gzip -t "$tmp" 2>/dev/null; then
      # Keep last-known-good when space clearly allows it.
      avail_kb="$(free_kb "$VAULT")"
      if [ -f "$final" ] && is_uint "$avail_kb" && \
         [ "$avail_kb" -gt $(( $(stat -c%s "$tmp" 2>/dev/null || echo 0) / 1024 * 22 / 10 )) ]; then
        mv -f "$final" "$VAULT/system.tar.gz.prev" 2>/dev/null || true
        [ -f "$VAULT/system.sha256" ] && mv -f "$VAULT/system.sha256" "$VAULT/system.sha256.prev" 2>/dev/null || true
      fi
      if mv -f "$tmp" "$final"; then
        local sum=""
        if command -v sha256sum >/dev/null 2>&1; then
          sum="$(sha256sum "$final" 2>/dev/null | cut -d' ' -f1)"
          case "$sum" in
            ????????????????????????????????????????????????????????????????)
              printf '%s  %s\n' "$sum" "system.tar.gz" | atomic_write "$VAULT/system.sha256" || true ;;
          esac
        fi
        {
          echo "created=$(date '+%F %T')"
          echo "app_version=$APP_VERSION"
          echo "size=$(du -h "$final" 2>/dev/null | cut -f1)"
          echo "sha256=$sum"
        } | atomic_write "$VAULT/meta.txt" || true
        atomic_echo "$(date +%s)" "$STATE/vault-snapshot-at" || true
        rc=0
      fi
    else
      log "Vault snapshot failed verification; previous snapshot kept untouched."
    fi
  fi
  rm -f "$tmp" 2>/dev/null || true
  lock_release snapshot
  return "$rc"
}

vault_verify() { # vault_verify <tar.gz> <sha256-file-or-empty>
  [ -s "${1:-}" ] || return 1
  gzip -t "$1" 2>/dev/null || return 1
  if [ -n "${2:-}" ] && [ -f "$2" ]; then
    # A present-but-empty/corrupt checksum file is a failure, not a
    # reason to skip verification. A missing one (old vault) is OK.
    local want
    want="$(cut -d' ' -f1 "$2" 2>/dev/null | head -1)"
    case "$want" in
      ????????????????????????????????????????????????????????????????) ;;
      *) return 1 ;;
    esac
    command -v sha256sum >/dev/null 2>&1 || return 1
    ( cd "$(dirname "$1")" && sha256sum -c "$(basename "$2")" >/dev/null 2>&1 ) || return 1
  fi
  return 0
}

tar_members_safe() { # reject absolute/.. members and escaping links
  [ -s "${1:-}" ] || return 1
  local -a ps=()
  # Pass 1 (streamed): member names. quoting-style=escape keeps a
  # newline inside a name from hiding a traversal segment.
  tar --quoting-style=escape -tzf "$1" 2>/dev/null | \
    grep -Eq '^/|(^|/)\.\.(/|$)'
  ps=("${PIPESTATUS[@]}")
  [ "${ps[0]}" -eq 0 ] || return 1
  [ "${ps[1]}" -eq 0 ] && return 1
  [ "${ps[1]}" -le 1 ] || return 1
  # Pass 2 (streamed): link targets resolved against the member's own
  # directory (legit ../ symlinks inside a rootfs stay allowed), plus
  # any member written THROUGH an earlier symlink member.
  tar --quoting-style=escape -tvzf "$1" 2>/dev/null | awk '
    function resolve(dir, target,   n, parts, i, depth) {
      if (target ~ /^\//) return 0
      depth = 0
      n = split(dir, parts, "/")
      for (i = 1; i <= n; i++) if (parts[i] != "" && parts[i] != ".") depth++
      n = split(target, parts, "/")
      for (i = 1; i <= n; i++) {
        if (parts[i] == "..") { depth--; if (depth < 0) return 0 }
        else if (parts[i] != "" && parts[i] != ".") depth++
      }
      return 1
    }
    {
      mode = $1
      line = $0
      sub(/^[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +/, "", line)
      name = line; target = ""
      if (mode ~ /^l/ && index(line, " -> ") > 0) {
        name = substr(line, 1, index(line, " -> ") - 1)
        target = substr(line, index(line, " -> ") + 4)
      } else if (index(line, " link to ") > 0) {
        name = substr(line, 1, index(line, " link to ") - 1)
        target = substr(line, index(line, " link to ") + 9)
        # Hardlink targets are archive-root relative.
        if (!resolve("", target)) bad = 1
        target = ""
      }
      # No member may be written through an earlier symlink.
      n = split(name, parts, "/"); pref = ""
      for (i = 1; i < n; i++) {
        pref = (pref == "" ? parts[i] : pref "/" parts[i])
        if (pref in symlinks) bad = 1
      }
      if (mode ~ /^l/) {
        dir = name
        if (!sub(/\/[^\/]*$/, "", dir)) dir = ""
        if (target != "" && target !~ /^\// && !resolve(dir, target)) bad = 1
        symlinks[name] = 1
      }
    }
    END { exit (bad ? 1 : 0) }'
  ps=("${PIPESTATUS[@]}")
  [ "${ps[0]}" -eq 0 ] || return 1
  [ "${ps[1]}" -eq 0 ] || return 1
  return 0
}

vault_restore() {
  local src="" sum=""
  if vault_verify "$VAULT/system.tar.gz" "$VAULT/system.sha256"; then
    src="$VAULT/system.tar.gz"; sum="$VAULT/system.sha256"
  elif vault_verify "$VAULT/system.tar.gz.prev" "$VAULT/system.sha256.prev"; then
    log "Main vault snapshot is damaged; restoring last-known-good backup."
    src="$VAULT/system.tar.gz.prev"
  else
    [ -f "$VAULT/system.tar.gz" ] && log "Vault snapshot failed integrity check; not restoring it."
    return 1
  fi
  tar_members_safe "$src" || { log "Vault archive has unsafe paths; refusing restore."; return 1; }
  # Free-space gate: never extract multi-GB over the live tree blind.
  local need_kb avail_kb
  need_kb="$(gzip -l "$src" 2>/dev/null | awk 'NR==2{print int($2/1024)}')"
  avail_kb="$(free_kb "$HOME")"
  if is_uint "$need_kb" && is_uint "$avail_kb" && [ "$avail_kb" -lt $((need_kb / 3)) ]; then
    log "Vault restore skipped: not enough free space."
    return 1
  fi
  tar --no-same-owner -xzpf "$src" \
    --exclude='home/.opencode-apk/run.sh' \
    --exclude='home/.opencode-apk/inside.sh' \
    --exclude='home/.opencode-apk/web-password' \
    --exclude='home/.opencode-apk/web-pair-url' \
    --exclude='*/web-password' \
    --exclude='*/web-pair-url' \
    --exclude='*/service.json' \
    --exclude='*/web-repair-request' \
    -C "$FILES_ROOT" || return 1
  # Scripts in the snapshot may be older; current APK versions win.
  # Stale runtime state from the snapshot must not resurrect -- but
  # never delete state/locks belonging to a LIVE process: restore_cmd
  # holds .lock-snapshot across this call, and deleting it (or the
  # project locks) lets a concurrent snapshot/daemon start
  # over the half-restored tree. lock_acquire already steals
  # dead-owner locks safely; here we only sweep provably dead ones.
  rm -f "$STATE/proot-login-opts" "$STATE/running.pid" \
        "$STATE/direct-ok" "$STATE/web-ready" "$STATE/web-server.pid" "$STATE/web-pair-url" 2>/dev/null || true
  # A snapshot from before v2.3.0 may resurrect legacy IP/Tor state.
  cleanup_legacy_ip_system
  local _ld _lpid _lstart _lcur _lmtime
  for _ld in "$STATE"/.lock-*; do
    [ -d "$_ld" ] && [ ! -L "$_ld" ] || continue
    case "$_ld" in
      "$STATE/.lock-launch"|"$STATE/.lock-snapshot") continue ;;
    esac
    _lpid="$(cat "$_ld/pid" 2>/dev/null || true)"; _lpid="${_lpid%% *}"
    if is_uint "$_lpid" && [ "$_lpid" != "$BASHPID" ] && \
       kill -0 "$_lpid" 2>/dev/null; then
      _lstart="$(cat "$_ld/start" 2>/dev/null || true)"; _lstart="${_lstart%% *}"
      if [ -n "$_lstart" ]; then
        _lcur="$(proc_start "$_lpid")"
        # Live owner (pid+starttime match): preserve its lock.
        [ -n "$_lcur" ] && [ "$_lcur" = "$_lstart" ] && continue
      elif pid_is_ours "$_lpid" || pid_is "$_lpid" "inside.sh"; then
        continue
      fi
    elif [ -z "$_lpid" ]; then
      # Anonymous lock: owner may be between mkdir and pid write.
      _lmtime="$(stat -c %Y "$_ld" 2>/dev/null || echo 0)"
      [ "$(age_since "$_lmtime")" -le 60 ] && continue
    fi
    [ "$_lpid" = "$BASHPID" ] && continue
    rm -rf "$_ld" 2>/dev/null || true
  done
  # A restored .git regular file is a gitdir pointer to outside the
  # project (hooks/config execution on next git run): remove it.
  sanitize_project_git
  return 0
}

sanitize_project_git() {
  # Imported/restored .git must never execute on the next auto-commit:
  # drop hooks and dangerous config keys, keep the history itself.
  # A .git regular file (or symlink) is a gitdir pointer: git init /
  # auto-commit would operate on that external dir, hooks included.
  if [ -e "$PROJECT/.git" ] && [ ! -d "$PROJECT/.git" ]; then
    log "Removing imported .git pointer file (not a real repository)."
    rm -f "$PROJECT/.git" 2>/dev/null || true
    return 0
  fi
  [ -L "$PROJECT/.git" ] && { rm -f "$PROJECT/.git" 2>/dev/null || true; return 0; }
  [ -d "$PROJECT/.git" ] || return 0
  local h
  for h in "$PROJECT/.git/hooks"/*; do
    [ -e "$h" ] || continue
    case "$h" in *.sample) ;; *) rm -f "$h" 2>/dev/null || true ;; esac
  done
  if command -v git >/dev/null 2>&1; then
    local k
    for k in core.fsmonitor core.hooksPath core.sshCommand \
             core.pager credential.helper protocol.ext.allow; do
      git -C "$PROJECT" config --unset-all "$k" >/dev/null 2>&1 || true
    done
  fi
  return 0
}

project_sync_to_vault() {
  vault_writable || return 0
  [ -d "$PROJECT" ] || return 0
  # Never overwrite the only vault copy with an emptied project.
  local nfiles
  nfiles="$(find "$PROJECT" -type f -not -path '*/.git/*' 2>/dev/null | head -5 | wc -l)"
  if [ "$nfiles" -eq 0 ] && [ -f "$VAULT/project.tar.gz" ]; then
    log "Project sync skipped: project is empty, vault copy kept."
    return 0
  fi
  # Skip when nothing changed since the last sync (git index churn aside).
  # A future-dated stamp (clock skew) must not suppress sync forever.
  if [ -f "$VAULT/project.tar.gz" ] && [ -f "$STATE/project-sync-at" ] && \
     [ "$(age_since "$(stat -c %Y "$STATE/project-sync-at" 2>/dev/null || echo 0)")" -lt 999999999 ] && \
     [ -z "$(find "$PROJECT" -newer "$STATE/project-sync-at" \
       -not -path '*/.git/index' -not -name 'index.lock' -print -quit 2>/dev/null)" ]; then
    return 0
  fi
  local avail_kb; avail_kb="$(free_kb "$VAULT")"
  if is_uint "$avail_kb" && [ "$avail_kb" -lt 204800 ]; then
    log "Project sync skipped: low space on internal storage."
    return 0
  fi
  lock_acquire project || return 0
  if ! lock_acquire project-sync; then
    lock_release project
    return 0
  fi
  local tmp="$VAULT/project.tar.gz.tmp.$BASHPID"
  rm -f "$tmp" 2>/dev/null || true
  # Secrets never go to shared storage, even in the project archive.
  if nice -n 10 tar -czf "$tmp" \
       --exclude='opencodefiles/node_modules' --exclude='*/node_modules' \
       --exclude='*/.env' --exclude='*/.env.*' --exclude='*.pem' \
       --exclude='*.key' --exclude='*.p12' --exclude='*.pfx' \
       --exclude='*.jks' --exclude='*/id_rsa*' --exclude='*/id_ed25519*' \
       --exclude='*/id_ecdsa*' --exclude='*/credentials*' \
       --exclude='*secret*' --exclude='*/auth.json' \
       --exclude='*/auth.json*' --exclude='auth.json*' --exclude='*/web-password' --exclude='web-password' --exclude='*/web-pair-url' --exclude='web-pair-url' --exclude='*/service.json' --exclude='service.json' \
       --exclude='*.jsonc.bak' --exclude='*/opencode.json*.bak' \
       --exclude='*/.npmrc' \
       --exclude='*/.netrc' --exclude='*/.git-credentials' \
       --exclude='opencodefiles/.git/config' \
       -C "$HOME" opencodefiles 2>/dev/null && gzip -t "$tmp" 2>/dev/null; then
    [ -f "$VAULT/project.tar.gz" ] && \
      mv -f "$VAULT/project.tar.gz" "$VAULT/project.tar.gz.prev" 2>/dev/null || true
    if mv -f "$tmp" "$VAULT/project.tar.gz"; then
      local sum=""
      if command -v sha256sum >/dev/null 2>&1; then
        sum="$(sha256sum "$VAULT/project.tar.gz" 2>/dev/null | cut -d' ' -f1)"
        case "$sum" in
          ????????????????????????????????????????????????????????????????)
            printf '%s  %s\n' "$sum" "project.tar.gz" | atomic_write "$VAULT/project.sha256" || true ;;
        esac
      fi
      touch "$STATE/project-sync-at" 2>/dev/null || true
    fi
  fi
  rm -f "$tmp" 2>/dev/null || true
  lock_release project-sync
  lock_release project
  return 0
}

project_restore_from_vault() {
  [ -f "$VAULT/project.tar.gz" ] || return 0
  vault_verify "$VAULT/project.tar.gz" "$VAULT/project.sha256" || {
    log "Vault project archive is damaged; skipping project restore."; return 0; }
  tar_members_safe "$VAULT/project.tar.gz" || {
    log "Vault project archive has unsafe paths; skipping restore."; return 0; }
  local empty=0 newer=0
  [ -z "$(ls -A "$PROJECT" 2>/dev/null)" ] && empty=1
  # The every-exit project archive is usually newer than the weekly
  # system snapshot: after a system restore it must win, not be ignored.
  if [ -f "$VAULT/system.tar.gz" ] && \
     [ "$VAULT/project.tar.gz" -nt "$VAULT/system.tar.gz" ]; then
    newer=1
  fi
  # Never overwrite live work newer than the archive.
  if [ "$empty" != "1" ] && \
     [ -n "$(find "$PROJECT" -newer "$VAULT/project.tar.gz" \
       -not -path '*/.git/index' -not -name 'index.lock' -print -quit 2>/dev/null)" ]; then
    log "Project restore skipped: live project is newer than the vault copy."
    return 0
  fi
  if [ "$empty" = "1" ] || [ "$newer" = "1" ]; then
    if [ "$empty" != "1" ] && [ -d "$PROJECT" ]; then
      # Mandatory pre-restore copy: if it fails, do not extract.
      cp -a "$PROJECT" "$HOME/opencodefiles.pre-restore-$(date +%Y%m%d%H%M%S)" 2>/dev/null || {
        log "Project restore skipped: could not back up current project."
        return 0
      }
    fi
    tar --no-same-owner --no-same-permissions -xzf "$VAULT/project.tar.gz" -C "$HOME" 2>/dev/null || true
    sanitize_project_git
  fi
}

vault_status() {
  ui_title "Hidden vault" "survives uninstall · $VAULT"
  ui_kv "path" "$VAULT"
  if vault_writable; then
    ui_ok "Writable"
    ls "$VAULT" 2>/dev/null | while read -r _f; do ui_info "$_f"; done
    :
    if [ -f "$VAULT/system.tar.gz" ]; then
      ui_kv "integrity" "$(vault_verify "$VAULT/system.tar.gz" "$VAULT/system.sha256" && echo OK || echo 'FAILED — run opencode-snapshot')"
    fi
  else
    ui_warn "Not writable — grant storage permission"
  fi
  echo "Survives: cache wipe, app uninstall + reinstall."
  echo "NOTE: the vault is NOT encrypted. Credential files (.ssh, auth.json,"
  echo "      .env) are excluded from new snapshots, but the"
  echo "      snapshot still holds your system + project. Treat $VAULT"
  echo "      as private; do not share it. Older snapshots may contain"
  echo "      credentials - run opencode-snapshot to replace them."
  echo "Lost only if you delete $VAULT yourself or factory-reset."
}


# ---------------- Per-stage checkpoints (v2.2.7) ----------------
# Arsham: "save everything he download or install in every step
# fully". After EACH install stage succeeds, the daemon checkpoints
# download caches + state into $VAULT/cache/ (atomic tmp+rename, so
# a kill mid-copy never leaves a half file that looks complete) and,
# after the big stages, spawns a background vault snapshot. A kill,
# clear-data or reinstall mid-install therefore resumes from the
# furthest saved step instead of re-downloading. Checkpoint failure
# never fails the stage. Downloaded files are kept, not deleted.
VAULT_CACHE="$VAULT/cache"

# Atomic copy: skip when dest already has the same size (dest is
# only ever created by rename, so same size = complete copy).
cache_copy_atomic() { # <src> <dest>
  local src="$1" dest="$2" tmp="" ssize="" dsize="" avail=""
  [ -f "$src" ] && [ -s "$src" ] || return 1
  mkdir -p "$(dirname "$dest")" 2>/dev/null || return 1
  ssize="$(stat -c %s "$src" 2>/dev/null || echo 0)"
  if [ -f "$dest" ]; then
    dsize="$(stat -c %s "$dest" 2>/dev/null || echo -1)"
    [ "$dsize" = "$ssize" ] && return 0
  fi
  avail="$(free_kb "$(dirname "$dest")")"
  if is_uint "$avail" && is_uint "$ssize" && [ "$avail" -lt $((ssize / 1024 + 10240)) ]; then
    log "Checkpoint copy skipped (low space): $dest"
    return 1
  fi
  tmp="$dest.tmp.$BASHPID"
  rm -f "$tmp" 2>/dev/null || true
  if cp "$src" "$tmp" 2>/dev/null && mv -f "$tmp" "$dest" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

# Copy a directory of downloaded .deb files (apt archives) one by
# one, atomically; already-saved files are skipped by size.
cache_copy_debs() { # <src-dir> <dest-dir>
  local src="$1" dest="$2" f n=0
  [ -d "$src" ] || return 0
  mkdir -p "$dest" 2>/dev/null || return 0
  for f in "$src"/*.deb; do
    [ -f "$f" ] || continue
    cache_copy_atomic "$f" "$dest/$(basename "$f")" && n=$((n + 1))
  done
  [ "$n" -gt 0 ] && log "Checkpoint: $n downloaded package file(s) saved from $src"
  return 0
}

guest_rootfs_dir() {
  local r
  for r in "$PREFIX/var/lib/proot-distro/containers/debian/rootfs" \
           "$PREFIX/var/lib/proot-distro/installed-rootfs/debian"; do
    [ -d "$r" ] && { printf '%s\n' "$r"; return 0; }
  done
  return 1
}

# Background full snapshot after big stages: detached, lock-guarded
# inside vault_snapshot (busy = skip), never blocks the next stage.
checkpoint_snapshot_bg() {
  local self="$HOME/.opencode-apk/run.sh"
  [ -f "$self" ] || self="$0"
  [ -f "$self" ] || return 0
  spawn_detached "$STATE/vault-snapshot.log" \
    "${BASH:-bash}" "$self" vault-snapshot-bg || true
  log "Background vault snapshot spawned (pid $DETACHED_PID); install continues."
}

stage_checkpoint() { # <stage label>
  local label="$1" logf="$STATE/install.log"
  case "$label" in
    "Storage + hidden vault"|"Hidden vault snapshot") return 0 ;;
  esac
  vault_writable || { log "Checkpoint skipped (vault not writable): $label"; return 0; }
  echo "Saving checkpoint: $label ..." >> "$logf" 2>/dev/null || true
  mkdir -p "$VAULT_CACHE" 2>/dev/null || return 0
  # Download caches: rootfs tarball (complete only: no .url sidecar
  # means verified cache; a partial is saved too, with its sidecar,
  # so the download resumes instead of restarting).
  cache_copy_atomic "$STATE/debian-rootfs.tar.xz" \
    "$VAULT_CACHE/debian-rootfs.tar.xz" || true
  cache_copy_atomic "$STATE/debian-rootfs.tar.xz.url" \
    "$VAULT_CACHE/debian-rootfs.tar.xz.url" || true
  if [ -s "$STATE/debian-rootfs.tar.xz" ] && [ ! -f "$STATE/debian-rootfs.tar.xz.url" ]; then
    rm -f "$VAULT_CACHE/debian-rootfs.tar.xz.url" 2>/dev/null || true
  fi
  # OpenCode installer script cache (binary itself is in the
  # snapshot; the installer script avoids a re-download).
  cache_copy_atomic "$STATE/opencode-installer.sh" \
    "$VAULT_CACHE/opencode-installer.sh" || true
  # apt download caches, host + guest.
  cache_copy_debs "$PREFIX/var/cache/apt/archives" "$VAULT_CACHE/host-apt"
  local rootfs=""; rootfs="$(guest_rootfs_dir || true)"
  [ -n "$rootfs" ] && cache_copy_debs "$rootfs/var/cache/apt/archives" \
    "$VAULT_CACHE/guest-apt"
  # State: install-state, apt-mirror winner, config, marker list.
  cache_copy_atomic "$INSTALL_STATE_FILE" "$VAULT_CACHE/install-state" || true
  cache_copy_atomic "$STATE/apt-mirror" "$VAULT_CACHE/apt-mirror" || true
  cache_copy_atomic "$STATE/config.env" "$VAULT_CACHE/config.env" || true
  {
    echo "stage=$label"
    echo "saved_at=$(date '+%F %T')"
    echo "app_version=$APP_VERSION"
    local m
    for m in installed tools-installed tools-v2-installed \
             tools-v3-installed dev-tools-installed; do
      [ -f "$STATE/$m" ] && echo "marker=$m"
    done
    debian_ok && echo "debian_ok=1" || echo "debian_ok=0"
  } | atomic_write "$VAULT_CACHE/checkpoint.txt" || true
  # Plain line for the dashboard substatus (ui_substatus greps Saved:).
  echo "Saved: $label checkpoint in hidden vault" >> "$logf" 2>/dev/null || true
  log "Saved step checkpoint: $label (vault cache updated)."
  case "$label" in
    "Debian Linux download"|"Linux tools"|"Official OpenCode Web (latest)")
      checkpoint_snapshot_bg ;;
  esac
  return 0
}

# Restore $VAULT/cache into place before install stages. Payloads
# are verified before any marker is restored: a marker without its
# payload must never fake-complete a stage (debian_ok and the guest
# core-command checks remain the truth).
cache_restore_from_vault() {
  [ -d "$VAULT_CACHE" ] || return 0
  vault_writable || return 0
  local restored=0
  # Rootfs tarball: only when we have none (or only a smaller
  # partial), and only trusted after xz integrity check when xz
  # exists; ensure_debian re-verifies before installing either way.
  if [ -s "$VAULT_CACHE/debian-rootfs.tar.xz" ]; then
    local have=0 want=0
    [ -f "$STATE/debian-rootfs.tar.xz" ] && \
      have="$(stat -c %s "$STATE/debian-rootfs.tar.xz" 2>/dev/null || echo 0)"
    want="$(stat -c %s "$VAULT_CACHE/debian-rootfs.tar.xz" 2>/dev/null || echo 0)"
    if [ "$want" -gt "$have" ]; then
      if cache_copy_atomic "$VAULT_CACHE/debian-rootfs.tar.xz" \
           "$STATE/debian-rootfs.tar.xz"; then
        if [ -f "$VAULT_CACHE/debian-rootfs.tar.xz.url" ]; then
          cache_copy_atomic "$VAULT_CACHE/debian-rootfs.tar.xz.url" \
            "$STATE/debian-rootfs.tar.xz.url" || true
        else
          rm -f "$STATE/debian-rootfs.tar.xz.url" 2>/dev/null || true
        fi
        if command -v xz >/dev/null 2>&1 && \
           ! xz -t "$STATE/debian-rootfs.tar.xz" 2>/dev/null && \
           [ ! -f "$STATE/debian-rootfs.tar.xz.url" ]; then
          log "Vault-cached Debian rootfs is corrupt; discarding it."
          rm -f "$STATE/debian-rootfs.tar.xz"
        else
          restored=1
          log "Restored Debian rootfs tarball from hidden vault cache (no re-download)."
        fi
      fi
    fi
  fi
  cache_copy_atomic "$VAULT_CACHE/opencode-installer.sh" \
    "$STATE/opencode-installer.sh" && restored=1 || true
  # apt caches back into place so apt reuses downloaded .debs.
  cache_copy_debs "$VAULT_CACHE/host-apt" "$PREFIX/var/cache/apt/archives"
  local rootfs=""; rootfs="$(guest_rootfs_dir || true)"
  [ -n "$rootfs" ] && cache_copy_debs "$VAULT_CACHE/guest-apt" \
    "$rootfs/var/cache/apt/archives"
  # apt-mirror winner + config: never overwrite live local files.
  if [ ! -f "$STATE/apt-mirror" ] && [ -f "$VAULT_CACHE/apt-mirror" ]; then
    cache_copy_atomic "$VAULT_CACHE/apt-mirror" "$STATE/apt-mirror" && \
      log "Restored apt mirror choice from hidden vault cache." || true
  fi
  if [ ! -f "$STATE/config.env" ] && [ -f "$VAULT_CACHE/config.env" ]; then
    cache_copy_atomic "$VAULT_CACHE/config.env" "$STATE/config.env" || true
  fi
  # Saved install-state is information only: restoring it as the
  # live state would resurrect a dead daemon pid and confuse the
  # viewer freshness gate.
  cache_copy_atomic "$VAULT_CACHE/install-state" \
    "$STATE/install-state.checkpoint" || true
  # Markers only with verified payload present in the rootfs.
  if debian_ok && [ -n "$rootfs" ]; then
    if [ -x "$rootfs/usr/bin/git" ] && [ -x "$rootfs/usr/bin/curl" ] && \
       [ -x "$rootfs/usr/bin/tmux" ]; then
      touch "$STATE/tools-installed" 2>/dev/null || true
    fi
    if [ -x "$rootfs/root/.opencode/bin/opencode" ] || \
       [ -x "$rootfs/usr/local/bin/opencode" ]; then
      touch "$STATE/installed" "$STATE/tools-installed" 2>/dev/null || true
      log "Verified OpenCode payload in rootfs; install markers restored."
    fi
  fi
  [ "$restored" = "1" ] && \
    echo "Saved: restored download cache from hidden vault" \
      >> "$STATE/install.log" 2>/dev/null || true
  return 0
}

# ---------------- Background installer daemon (v2.2.4) ----------------
# First-install stages run in a detached daemon (spawn_detached,
# hidden mode
# install-daemon) so closing the app/activity no longer stops the
# download/install: the terminal session can die, the daemon (own
# session, wake-lock held) keeps going and writes progress to
# $STATE/install-state + install.log. The installer screen is only a
# viewer polling that state; reopening reattaches to the same daemon
# and never restarts a running stage. Ctrl+C closes the viewer only.
# Honest limit: Android's phantom-process killer can still kill any
# background process; daemon + wake-lock + idempotent resume stages
# are the defense, and a killed daemon is resumed on reopen.
INSTALL_STATE_FILE="$STATE/install-state"
INSTALL_STARTED=0
INSTALL_STAGE_STARTED=0
INSTALL_DONE_SECS=",,,,,,"
INSTALL_DAEMON_PID=""
INSTALL_SPAWNED_PID=""
INSTALL_SPAWNED_AT=0
IS_STATUS=""; IS_STAGE=""; IS_STAGE_IDX=0; IS_PCT=0; IS_PID=""
IS_START=""; IS_STARTED=0; IS_STAGE_STARTED=0; IS_EXIT=0; IS_DONE_SECS=""

install_state_write() { # <status> <pct> <stage_idx> <exit_code> <stage label>
  local status="$1" pct="$2" idx="$3" rc="$4" label="${5:-}"
  {
    printf 'status=%s\n' "$status"
    printf 'stage=%s\n' "$label"
    printf 'stage_idx=%s\n' "$idx"
    printf 'pct=%s\n' "$pct"
    printf 'pid=%s\n' "${INSTALL_DAEMON_PID:-$BASHPID}"
    printf 'start=%s\n' "$(proc_start "${INSTALL_DAEMON_PID:-$BASHPID}")"
    printf 'started=%s\n' "$INSTALL_STARTED"
    printf 'stage_started=%s\n' "$INSTALL_STAGE_STARTED"
    printf 'exit_code=%s\n' "$rc"
    printf 'done_secs=%s\n' "$INSTALL_DONE_SECS"
    printf 'updated=%s\n' "$(date +%s)"
  } | atomic_write "$INSTALL_STATE_FILE" || true
}

install_state_read() {
  IS_STATUS=""; IS_STAGE=""; IS_STAGE_IDX=0; IS_PCT=0; IS_PID=""
  IS_START=""; IS_STARTED=0; IS_STAGE_STARTED=0; IS_EXIT=0; IS_DONE_SECS=""
  [ -f "$INSTALL_STATE_FILE" ] || return 1
  local k v
  while IFS='=' read -r k v; do
    case "$k" in
      status) IS_STATUS="$v" ;;
      stage) IS_STAGE="$v" ;;
      stage_idx) is_uint "$v" && IS_STAGE_IDX="$v" ;;
      pct) is_uint "$v" && IS_PCT="$v" ;;
      pid) is_uint "$v" && IS_PID="$v" ;;
      start) IS_START="$v" ;;
      started) is_epoch "$v" && IS_STARTED="$v" ;;
      stage_started) is_epoch "$v" && IS_STAGE_STARTED="$v" ;;
      exit_code) is_uint "$v" && IS_EXIT="$v" ;;
      done_secs) IS_DONE_SECS="$v" ;;
    esac
  done < "$INSTALL_STATE_FILE" 2>/dev/null
  [ -n "$IS_STATUS" ]
}

# A daemon counts as running only if pid + /proc starttime match the
# recorded identity and the cmdline is this script (recycled PIDs and
# stale state from a killed daemon never block a resume).
install_daemon_running() {
  install_state_read || return 1
  [ "$IS_STATUS" = "running" ] || return 1
  is_uint "$IS_PID" || return 1
  kill -0 "$IS_PID" 2>/dev/null || return 1
  if [ -n "$IS_START" ]; then
    [ "$(proc_start "$IS_PID")" = "$IS_START" ] || return 1
  fi
  pid_is_ours "$IS_PID"
}

# Live install-daemon lock holder pid, or empty. Lets the viewer
# tell "daemon alive but state not written yet" from "daemon dead"
# without ever guessing (guessing caused the v2.2.5 duplicate race:
# viewer ran stages inline while the detached daemon also ran them).
install_lock_holder() {
  local pid="" start=""
  pid="$(cat "$STATE/.lock-install-daemon/pid" 2>/dev/null || true)"
  pid="${pid%% *}"
  is_uint "$pid" || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  start="$(cat "$STATE/.lock-install-daemon/start" 2>/dev/null || true)"
  start="${start%% *}"
  if [ -n "$start" ]; then
    [ "$(proc_start "$pid")" = "$start" ] || return 0
  fi
  pid_is_ours "$pid" && printf '%s\n' "$pid"
  return 0
}

install_stage_idx_of() { # <label> -> index in the fixed stage list
  case "$1" in
    "Storage + hidden vault") echo 0 ;;
    "Termux packages"|"Termux packages + Tor") echo 1 ;;
    "Debian Linux download") echo 2 ;;
    "Linux tools") echo 3 ;;
    "Official OpenCode Web (latest)"|"Official OpenCode CLI (latest)") echo 4 ;;
    "Project ~/opencodefiles") echo 5 ;;
    "Hidden vault snapshot") echo 6 ;;
    *) echo 0 ;;
  esac
}

# Daemon-side stage runner: no dashboard, state file + install.log.
run_stage_daemon() { # <target_pct> <label> <cmd...>
  local target="$1" label="$2"; shift 2
  local logf="$STATE/install.log" idx rc start secs
  idx="$(install_stage_idx_of "$label")"
  INSTALL_STAGE_STARTED="$(date +%s)"
  install_state_write running "$target" "$idx" 0 "$label"
  : >> "$logf" 2>/dev/null || true
  echo "=== $label :: $* ===" >> "$logf"
  start="$(date +%s)"
  "$@" >> "$logf" 2>&1
  rc=$?
  secs=$(( $(date +%s) - start ))
  if [ "$rc" -eq 0 ]; then
    # Record done seconds per stage index (csv, sparse ok).
    local -a _ds=()
    IFS=',' read -r -a _ds <<< "$INSTALL_DONE_SECS"
    _ds[$idx]="$(ui_fmt_time "$secs")"
    local _i; for _i in 0 1 2 3 4 5 6; do _ds[$_i]="${_ds[$_i]:-}"; done
    INSTALL_DONE_SECS="$(IFS=','; echo "${_ds[*]}")"
    install_state_write running "$target" "$idx" 0 "$label"
    # Save this step fully before moving on (v2.2.7); a checkpoint
    # failure must never fail a stage that already succeeded.
    stage_checkpoint "$label" || true
  else
    install_state_write failed "$target" "$idx" "$rc" "$label"
    log "Install stage failed: $label (exit $rc). State kept for viewer; reopen resumes."
  fi
  return "$rc"
}

init_project_stage() { login_debian init-project || true; }
snapshot_stage() {
  if vault_writable; then
    # A background checkpoint snapshot may still be running: wait
    # for it (bounded), then take the fresh final snapshot so the
    # vault always ends with the completed system.
    local waited=0 holder=""
    while [ "$waited" -lt 900 ]; do
      holder="$(cat "$STATE/.lock-snapshot/pid" 2>/dev/null || true)"
      holder="${holder%% *}"
      if is_uint "$holder" && [ "$holder" != "$BASHPID" ] && \
         kill -0 "$holder" 2>/dev/null && pid_is_ours "$holder"; then
        sleep 5; waited=$((waited + 5)); continue
      fi
      break
    done
    vault_snapshot || log "Vault snapshot failed; run opencode-snapshot later."
  fi
  return 0
}

# The actual first-install stages (daemon side). Stage list, order,
# labels and percent targets are unchanged from the viewer-era UI.
# Every stage is idempotent, so a resumed daemon re-running a stage
# that already finished is a fast no-op (markers/debian_ok/apt).
install_stages_run() {
  local rc=0
  # Stage 0 (storage) is handled interactively by the viewer before
  # the daemon starts; mark it done so the dashboard agrees.
  INSTALL_STAGE_STARTED="$(date +%s)"
  install_state_write running 5 0 0 "Storage + hidden vault"
  # Saved downloads from a previous attempt/reinstall come back
  # first, so no stage re-downloads what the vault already holds.
  cache_restore_from_vault || true
  # Restore path: no downloads at all.
  if [ -f "$VAULT/system.tar.gz" ] && [ ! -f "$STATE/installed" ]; then
    if run_stage_daemon 80 "Debian Linux download" vault_restore; then
      fix_mirror
      if debian_ok; then
        run_stage_daemon 90 "Linux tools" true
        project_restore_from_vault
        touch "$STATE/installed" "$STATE/tools-installed"
        login_debian version >/dev/null 2>&1 || \
          log "Vault restored; OpenCode version probe failed, will self-repair on open."
        run_stage_daemon 100 "Hidden vault snapshot" true
        log "Restored from hidden vault. Nothing was re-downloaded."
        return 0
      fi
    fi
    log "Vault restore incomplete; falling back to fresh install."
  fi
  run_stage_daemon 25 "Termux packages" ensure_termux_packages || return $?
  run_stage_daemon 50 "Debian Linux download" ensure_debian || return $?
  run_stage_daemon 70 "Linux tools" login_debian install-tools || return $?
  run_stage_daemon 88 "Official OpenCode Web (latest)" login_debian install-opencode || return $?
  run_stage_daemon 93 "Project ~/opencodefiles" init_project_stage || true
  # All stages succeeded; even if only the version probe fails the
  # marker MUST be set or the installer repeats on every launch.
  touch "$STATE/installed" "$STATE/tools-installed"
  login_debian version >/dev/null 2>&1 || \
    log "Setup stages complete; OpenCode version probe failed, will self-repair on open."
  run_stage_daemon 100 "Hidden vault snapshot" snapshot_stage || true
  project_sync_to_vault
  return 0
}

install_daemon_main() {
  INSTALL_DAEMON_PID="$BASHPID"
  UI_QUIET=1
  # Resume keeps the original start time (elapsed keeps counting
  # across app closes) unless it is stale/corrupt. Reading the old
  # state is fast; everything slow (lock grace, wake-lock timeout)
  # happens AFTER the running state below is on disk, so the viewer
  # can never mistake a just-spawned daemon for a dead one.
  INSTALL_STARTED="$(date +%s)"
  local _prev_status="" _prev_pid=""
  if install_state_read; then
    _prev_status="$IS_STATUS"; _prev_pid="$IS_PID"
    if is_epoch "$IS_STARTED" && [ "$IS_STARTED" -gt 0 ] && \
       [ "$(age_since "$IS_STARTED")" -lt 21600 ]; then
      INSTALL_STARTED="$IS_STARTED"
      INSTALL_DONE_SECS="$IS_DONE_SECS"
    fi
  fi
  INSTALL_STAGE_STARTED="$(date +%s)"
  # Write running state IMMEDIATELY -- unless a live daemon already
  # owns the lock/state: a duplicate spawn must not overwrite the
  # real daemon's pid with its own soon-dead pid.
  local _holder; _holder="$(install_lock_holder)"
  if [ -z "$_holder" ] && ! { [ "$_prev_status" = "running" ] && \
       is_uint "$_prev_pid" && [ "$_prev_pid" != "$BASHPID" ] && \
       pid_is_ours "$_prev_pid"; }; then
    install_state_write running 0 0 0 "Storage + hidden vault"
  fi
  # One daemon only: a second spawn (reopen race) exits and the
  # viewer attaches to the daemon that holds the lock/state.
  if ! lock_acquire install-daemon; then
    log "Install daemon already running; duplicate exiting."
    return 0
  fi
  # Lock owner now: state definitely carries OUR pid (covers the
  # race where a duplicate wrote first and then exited).
  install_state_write running 0 0 0 "Storage + hidden vault"
  # Wake-lock for the whole install, after state+lock so its
  # possible 5s timeout can never delay the running state.
  if command -v termux-wake-lock >/dev/null 2>&1; then
    timeout 5 termux-wake-lock >/dev/null 2>&1 || true
  fi
  log "Install daemon started (pid $BASHPID); closing the app will not stop setup."
  local rc=0
  install_stages_run || rc=$?
  if [ "$rc" -eq 0 ]; then
    install_state_write done 100 6 0 "Hidden vault snapshot"
    log "Install daemon finished: setup complete."
  else
    # run_stage_daemon already recorded the failed stage; keep it.
    install_state_read || true
    [ "$IS_STATUS" = "failed" ] || \
      install_state_write failed "$IS_PCT" "$IS_STAGE_IDX" "$rc" "$IS_STAGE"
    log "Install daemon finished: setup failed (exit $rc); reopen resumes."
  fi
  lock_release install-daemon
  return "$rc"
}

# Spawn the detached daemon via spawn_detached (setsid -> python3
# -> perl -> busybox -> nohup+HUP-ignore). Returns 0 whenever the
# detached spawn was issued; the daemon's state file appearing (or
# not yet) NEVER decides success -- the viewer loop waits for state
# and only respawns when the spawned pid is provably dead with no
# live lock holder. Returns 1 only if run.sh itself is missing
# (the one case where inline install is allowed).
install_daemon_spawn() {
  local self="$HOME/.opencode-apk/run.sh"
  [ -f "$self" ] || self="$0"
  [ -f "$self" ] || return 1
  spawn_detached "$STATE/install-daemon.log" \
    "${BASH:-bash}" "$self" install-daemon || true
  INSTALL_SPAWNED_PID="$DETACHED_PID"
  INSTALL_SPAWNED_AT="$(date +%s)"
  log "Install daemon detached via $DETACHED_METHOD (pid $DETACHED_PID); safe to close the app."
  return 0
}

first_install_ui() {
  UI_QUIET=1
  ui_register_stages "Storage + hidden vault" "Termux packages" \
    "Debian Linux download" "Linux tools" "Official OpenCode Web (latest)" \
    "Project ~/opencodefiles" "Hidden vault snapshot"
  ui_header
  ui_done_cursor
  # Storage permission needs the user + Android prompt: foreground,
  # before the background daemon starts.
  ensure_storage || true
  # Re-enter the alternate screen (ui_done_cursor left it for the
  # storage prompt): without this the dashboard redraws on the
  # normal buffer, wipes scrollback, and Ctrl+C kills the viewer
  # with no trap (audit 04 P0).
  if [ -t 1 ] && [ "${UI_ENABLED:-1}" = "1" ] && [ -z "${NO_COLOR:-}" ]; then
    ui_enter
  else
    printf '\033[?25l'
  fi
  UI_STAGE_STATE[0]="done"; UI_PCT=5
  ui_dashboard 50

  # Already finished while the app was closed: show the result.
  if install_state_read && [ "$IS_STATUS" = "done" ] && [ -f "$STATE/installed" ]; then
    local i
    for i in "${!UI_STAGES[@]}"; do UI_STAGE_STATE[$i]="done"; done
    UI_PCT=100; UI_PCT10=1000
    ui_dashboard 1000
    ui_success_screen
    return 0
  fi

  # Start the daemon unless one is already running (reopen during
  # install reattaches; a failed/killed daemon resumes idempotently).
  if ! install_daemon_running; then
    if ! install_daemon_spawn; then
      # spawn_detached always finds a method (nohup at worst), so
      # this is only reachable if run.sh itself is missing: inline
      # as a last resort, still with state + progress.
      log "Could not spawn install daemon; running installer inline (keep app open)."
      INSTALL_STARTED="$(date +%s)"; INSTALL_DAEMON_PID="$BASHPID"
      if install_stages_run; then
        install_state_write done 100 6 0 "Hidden vault snapshot"
        local i
        for i in "${!UI_STAGES[@]}"; do UI_STAGE_STATE[$i]="done"; done
        ui_dashboard 1000
        ui_success_screen
        return 0
      fi
      install_state_read || true
      UI_STAGE_STATE[$IS_STAGE_IDX]="failed"
      ui_dashboard "$UI_PCT10"
      ui_leave
      echo
      echo "  ${C_RED}✗ Stage failed:${C_RST} $IS_STAGE (exit $IS_EXIT)"
      show_failure_tail "$STATE/install.log"
      echo "  Full log: ~/.opencode-apk/install.log"
      return 1
    fi
  fi

  # Viewer loop: poll daemon state + log. Ctrl+C exits the viewer
  # only (ui_enter trap); the detached daemon is in another session
  # and keeps downloading/installing with the app closed.
  # Freshness rule (v2.2.6): after we spawn a daemon, state whose
  # pid is not the spawned pid is STALE (previous failed/done run)
  # until the daemon writes its own -- acting on it caused the
  # v2.2.5 duplicate-inline race and instant false "failed".
  # While the spawned pid (or a live lock holder) may be alive we
  # only wait, however long state takes; respawn happens only when
  # the spawned pid is provably dead AND no daemon holds the lock,
  # bounded to 3 restarts. Inline is never run from here.
  local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  local i=0 restarts=0 target10 step j synced_start=0 holder=""
  while :; do
    install_state_read || IS_STATUS=""
    if [ -n "$INSTALL_SPAWNED_PID" ] && [ "$IS_PID" != "$INSTALL_SPAWNED_PID" ]; then
      if install_daemon_running; then
        # Our spawn was the duplicate; attach to the real daemon.
        INSTALL_SPAWNED_PID=""
      elif is_uint "$INSTALL_SPAWNED_PID" && kill -0 "$INSTALL_SPAWNED_PID" 2>/dev/null; then
        holder="$(install_lock_holder)"
        UI_STAGE_STATE[0]="done"; UI_STAGE_STATE[1]="active"
        UI_SUB="Starting background setup..."
        i=$(( (i + 1) % 10 )); UI_SPIN="${frames[$i]}"
        ui_dashboard 50
        sleep 0.25
        continue
      else
        holder="$(install_lock_holder)"
        if [ -n "$holder" ]; then
          # Another daemon holds the lock; wait for its state.
          UI_SUB="Starting background setup..."
          i=$(( (i + 1) % 10 )); UI_SPIN="${frames[$i]}"
          ui_dashboard 50
          sleep 0.25
          continue
        fi
        # Spawned daemon provably dead, nobody holds the lock.
        restarts=$((restarts + 1))
        INSTALL_SPAWNED_PID=""
        if [ "$restarts" -gt 3 ]; then
          ui_leave
          echo
          echo "  Setup could not start in background. Reopen the app;"
          echo "  it resumes automatically. Full log: ~/.opencode-apk/install.log"
          return 1
        fi
        log "Install daemon died before writing state; respawning (attempt $restarts/3)."
        UI_SUB="Setup was interrupted; resuming in background..."
        ui_dashboard "$UI_PCT10"
        if ! install_daemon_spawn; then
          ui_leave
          echo
          echo "  Setup could not start (launcher missing). Reopen the app."
          return 1
        fi
        continue
      fi
    fi
    if [ -z "$IS_STATUS" ]; then
      # No state at all and no spawn pending (state deleted while a
      # daemon runs, or first ever spawn failed to write): wait for
      # a live lock holder, else respawn bounded. Never hang, never
      # run inline.
      holder="$(install_lock_holder)"
      if [ -n "$holder" ] || install_daemon_running; then
        UI_SUB="Starting background setup..."
        i=$(( (i + 1) % 10 )); UI_SPIN="${frames[$i]}"
        ui_dashboard 50
        sleep 0.25
        continue
      fi
      restarts=$((restarts + 1))
      if [ "$restarts" -gt 3 ]; then
        ui_leave
        echo
        echo "  Setup could not start in background. Reopen the app;"
        echo "  it resumes automatically. Full log: ~/.opencode-apk/install.log"
        return 1
      fi
      log "No install state and no live daemon; respawning (attempt $restarts/3)."
      if ! install_daemon_spawn; then
        ui_leave
        echo
        echo "  Setup could not start (launcher missing). Reopen the app."
        return 1
      fi
      continue
    fi
    # Elapsed counts from the daemon's original start, across reopens
    # (sync once, from fresh state only).
    if [ "$synced_start" = "0" ]; then
      synced_start=1
      if is_epoch "$IS_STARTED" && [ "$IS_STARTED" -gt 0 ] && \
         [ "$(age_since "$IS_STARTED")" -lt 21600 ]; then
        UI_START="$IS_STARTED"
      fi
    fi
    # Stage states from daemon state.
    local -a _ds=()
    IFS=',' read -r -a _ds <<< "$IS_DONE_SECS"
    for j in "${!UI_STAGES[@]}"; do
      UI_STAGE_SECS[$j]="${_ds[$j]:-}"
      if [ "$IS_STATUS" = "done" ] || [ "$j" -lt "$IS_STAGE_IDX" ]; then
        UI_STAGE_STATE[$j]="done"
      elif [ "$j" -eq "$IS_STAGE_IDX" ]; then
        if [ "$IS_STATUS" = "failed" ]; then UI_STAGE_STATE[$j]="failed"
        else UI_STAGE_STATE[$j]="active"; fi
      else
        UI_STAGE_STATE[$j]="pending"
      fi
    done
    UI_STAGE_STATE[0]="done"
    target10=$((IS_PCT * 10))
    case "$IS_STATUS" in
      done)
        UI_PCT=100; UI_PCT10=1000; UI_SUB=""; UI_PROGRESS_LINE=""
        ui_dashboard 1000
        ui_success_screen
        sleep 1
        return 0 ;;
      failed)
        ui_dashboard "$UI_PCT10"
        ui_leave
        echo
        echo "  ${C_RED}✗ Stage failed:${C_RST} $IS_STAGE (exit $IS_EXIT)"
        show_failure_tail "$STATE/install.log"
        echo
        echo "  Full log: ~/.opencode-apk/install.log"
        echo "  Reopen the app; setup resumes automatically in background."
        return 1 ;;
      running)
        if ! install_daemon_running; then
          # Daemon was killed (phantom killer) while we watched:
          # resume it (stages are idempotent), bounded retries.
          restarts=$((restarts + 1))
          if [ "$restarts" -gt 3 ]; then
            ui_leave
            echo
            echo "  Setup was killed by Android repeatedly. Reopen the app;"
            echo "  it resumes automatically. Full log: ~/.opencode-apk/install.log"
            return 1
          fi
          log "Install daemon died mid-stage; resuming (attempt $restarts/3)."
          UI_SUB="Setup was interrupted; resuming in background..."
          ui_dashboard "$UI_PCT10"
          INSTALL_SPAWNED_PID=""
          if ! install_daemon_spawn; then
            ui_leave
            echo
            echo "  Setup could not restart (launcher missing). Reopen the app."
            return 1
          fi
          continue
        fi
        if [ "$UI_PCT10" -lt $((target10 - 20)) ]; then
          step=$(( (target10 - 20 - UI_PCT10) / 14 + 1 ))
          UI_PCT10=$((UI_PCT10 + step))
        elif [ "$target10" -gt 0 ] && [ "$UI_PCT10" -lt $((target10 - 200)) ]; then
          UI_PCT10=$((target10 - 200))
        fi
        i=$(( (i + 1) % 10 )); UI_SPIN="${frames[$i]}"
        UI_FRAME=$((UI_FRAME + 1))
        ui_substatus
        ui_progress_parse
        ui_dashboard "$UI_PCT10"
        sleep 0.25 ;;
      *)
        sleep 0.3 ;;
    esac
  done
}

# Emit an approximate download total for an apt install so the
# installer dashboard can show MB size from the first second.
# Best-effort: --print-uris lists each .deb URL + size; failures
# just mean no size line (substatus still shows apt Get: lines).
apt_progress_emit() { # <label> <pkg...>
  local label="$1"; shift
  local total
  total="$(timeout 30 apt-get "${APT_OPTS[@]}" install -y --print-uris "$@" 2>/dev/null | \
    awk '/^'\''/{s+=$3} END{ if (s>0) printf "%.1f", s/1048576 }')"
  if [ -n "$total" ]; then
    printf '@@PROGRESS 0.0 %s %s\n' "$total" "$label"
    echo "==> Download size: about $total MB ($label)"
  fi
}

# One critical apt install attempt: success if apt succeeds OR
# proot-distro is present afterwards (concurrent installer won the
# dpkg lock; our apt exit 1 must not fail the stage or burn retries).
apt_install_critical_once() {
  timeout 300 apt-get "${APT_OPTS[@]}" install -y \
    proot-distro curl ca-certificates xz-utils tar
  local rc=$?
  [ "$rc" -eq 0 ] && return 0
  command -v proot-distro >/dev/null 2>&1
}

ensure_termux_packages() {
  fix_mirror
  repair_dpkg
  # Only proot-distro is launch-critical. curl/git/xz are optional:
  # missing optional tools must never make launch apt-dependent or
  # fail offline.
  if ! command -v proot-distro >/dev/null 2>&1; then
    echo "==> Installing PRoot-Distro + tools (one time, sequential)..."
    if ! retry timeout 300 apt-get "${APT_OPTS[@]}" update; then
      # Update can fail on dpkg/apt lock contention while another
      # process installs fine; if proot-distro appeared, we are done,
      # otherwise still try the install (lists may already exist).
      if command -v proot-distro >/dev/null 2>&1; then
        log "apt update failed but proot-distro is installed; continuing."
      else
        echo "apt update failed; trying install with existing package lists..."
      fi
    fi
    if ! command -v proot-distro >/dev/null 2>&1; then
      apt_progress_emit "Termux packages download" proot-distro curl ca-certificates xz-utils tar
      if ! retry apt_install_critical_once; then
        if command -v proot-distro >/dev/null 2>&1; then
          # Packages set up fine, apt exit 1 was lock contention
          # with a concurrent installer. Stage succeeds.
          echo "apt reported a failure but proot-distro is installed; continuing."
          log "Termux packages: apt failed but proot-distro present (lock contention); stage OK."
        else
          echo "Install failed; waiting for dpkg lock, repairing, retrying once..."
          sleep 5
          repair_dpkg
          timeout 300 apt-get "${APT_OPTS[@]}" install -y proot-distro curl ca-certificates xz-utils tar || true
          command -v proot-distro >/dev/null 2>&1 || return 1
          log "Termux packages: proot-distro present after lock retry; stage OK."
        fi
      fi
    fi
  fi
  local missing=""
  command -v curl >/dev/null 2>&1 || missing="$missing curl"
  command -v git >/dev/null 2>&1 || missing="$missing git"
  command -v xz >/dev/null 2>&1 || missing="$missing xz-utils"
  # util-linux provides setsid (not in the Termux bootstrap; its
  # absence forced the installer inline in v2.2.4). Best-effort
  # only: spawn_detached falls back to python3/perl/busybox/nohup,
  # so a failed util-linux install must never block launch.
  command -v setsid >/dev/null 2>&1 || missing="$missing util-linux"
  if [ -n "$missing" ]; then
    if [ ! -f "$STATE/installed" ] || [ "$MODE" = "repair" ]; then
      # First install / explicit IP command: try in the foreground,
      # best-effort. Failure degrades (direct connection), never blocks.
      echo "==> Installing optional tools:$missing (best effort)..."
      timeout 300 apt-get "${APT_OPTS[@]}" update || true
      # shellcheck disable=SC2086
      apt_progress_emit "Termux packages download" $missing ca-certificates
      # shellcheck disable=SC2086
      timeout 300 apt-get "${APT_OPTS[@]}" install -y $missing ca-certificates \
        || log "Optional tools not installed yet:$missing (continuing)."
    else
      # Installed system: background top-up at most once a day, under a
      # lock, so it cannot race foreground apt or spawn every launch.
      local stamp="$STATE/host-apt-topup-at" last=0
      [ -f "$stamp" ] && last="$(cat "$stamp" 2>/dev/null || echo 0)"
      if [ "$(age_since "$last")" -gt 86400 ]; then
        atomic_echo "$(date +%s)" "$stamp" || true
        (
          if lock_acquire host-apt; then
            # shellcheck disable=SC2086
            timeout 300 apt-get "${APT_OPTS[@]}" install -y $missing \
              >/dev/null 2>&1 || true
            lock_release host-apt
          fi
        ) >/dev/null 2>&1 &
      fi
    fi
  fi
  local stamp="$STATE/last-termux-upgrade" now last=0
  now="$(date +%s)"
  [ -f "$stamp" ] && last="$(cat "$stamp" 2>/dev/null || echo 0)"
  if [ "$MODE" = "update" ] && [ "$(age_since "$last")" -gt 604800 ] && [ -f "$STATE/installed" ]; then
    echo "==> Weekly Termux package upgrade..."
    if timeout 600 apt-get "${APT_OPTS[@]}" update && \
       timeout 900 apt-get "${APT_OPTS[@]}" -y upgrade; then
      atomic_echo "$now" "$stamp" || true
    fi
  fi
  command -v proot-distro >/dev/null 2>&1
}

debian_ok() {
  local r
  for r in "$PREFIX/var/lib/proot-distro/containers/debian/rootfs" \
           "$PREFIX/var/lib/proot-distro/installed-rootfs/debian"; do
    # A working bash is the real test; version files are corroboration.
    # A heuristic must never declare a working system broken.
    if [ -x "$r/bin/bash" ] && { [ -f "$r/etc/debian_version" ] || \
         [ -f "$r/etc/os-release" ] || [ -x "$r/usr/bin/env" ]; }; then
      return 0
    fi
  done
  return 1
}

# --- Debian download chain helpers (v2.2.3) ---
# Device-proven failure (Iran network): Docker Hub anonymous auth is
# blocked ("Unauthorized: 'debian:12' does not exist or is a private
# image") and the LXC index hrefs are URL-encoded
# (href="20261218_05%3A24/"), so the old literal-colon regex never
# matched and the LXC sources were silently skipped. Chain order is
# now: cached -> LXC direct -> TUNA mirror direct ->
# mirror.gcr.io -> public.ecr.aws -> docker.io (audit 08: TUNA direct
# is an independent CDN for the 95 MB rootfs; ECR mirrors Docker Hub).
# Every source logs its attempt and failure reason; nothing is
# silently skipped, and an Unauthorized OCI ref is never retried.
debian_cleanup_partial() {
  timeout 120 proot-distro remove debian >/dev/null 2>&1 || true
  rm -rf "$PREFIX/var/lib/proot-distro/containers/debian" \
         "$PREFIX/var/lib/proot-distro/installed-rootfs/debian"
}

# Parse the newest build dir from an LXC index page (stdin). Hrefs are
# URL-encoded (%3A for the colon); keep the encoded form for the URL.
# Fallback: link text carries the literal colon, re-encode it.
lxc_parse_latest() {
  local html latest
  html="$(cat)"
  latest="$(printf '%s' "$html" | \
    grep -oE 'href="[0-9]{8}_[0-9]{2}(%3A|:)[0-9]{2}/"' | tail -1 | \
    sed 's/^href="//; s/"$//; s|/$||')"
  if [ -z "$latest" ]; then
    latest="$(printf '%s' "$html" | \
      grep -oE '>[0-9]{8}_[0-9]{2}:[0-9]{2}/?<' | tail -1 | \
      sed 's/^>//; s|/\?<$||; s/:/%3A/')"
  fi
  printf '%s' "$latest"
}

debian_fetch() { # <url> <max_time> ; body on stdout
  curl -q -fsSL --proto '=https' --proto-redir '=https' \
    --max-time "${2:-30}" "$1"
}


# Resumable download with readable progress in the log (size every
# ~15s instead of a silent curl or a carriage-return progress bar).
debian_download() { # <url> <file>
  local url="$1" file="$2" pid rc=0 waited=0 size
  log "  Downloading Debian rootfs (~95 MB, resumable)..."
  curl -fL --proto '=https' --proto-redir '=https' --retry 5 \
    --retry-all-errors --connect-timeout 20 \
    -C - -o "$file" "$url" >/dev/null 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sleep 5
    waited=$((waited + 5))
    if [ -f "$file" ]; then
      size="$(stat -c %s "$file" 2>/dev/null || echo 0)"
      # Machine-readable size for the installer dashboard (total is
      # the known ~95 MB rootfs; grows if a build is ever bigger).
      awk -v b="$size" 'BEGIN{ d=b/1048576; t=(d>95?d:95);
        printf "@@PROGRESS %.1f %.1f Debian rootfs download\n", d, t }'
      if [ $((waited % 15)) -eq 0 ]; then
        log "  ... downloaded $((size / 1048576)) MB so far"
      fi
    fi
  done
  wait "$pid" || rc=$?
  # curl 33 = resume range beyond EOF: file already complete; the
  # checksum step decides whether it is trustworthy.
  if [ "$rc" -eq 33 ] && [ -s "$file" ]; then rc=0; fi
  size="$(stat -c %s "$file" 2>/dev/null || echo 0)"
  awk -v b="$size" 'BEGIN{ d=b/1048576; t=(d>95?d:95);
    printf "@@PROGRESS %.1f %.1f Debian rootfs download\n", d, t }'
  log "  Download finished: $size bytes (curl exit $rc)"
  return "$rc"
}

# Expected rootfs.tar.xz sha256 from a SHA256SUMS URL, or empty.
debian_sums_want() { # <sums_url>
  local sums want
  sums="$(debian_fetch "$1" 30 2>/dev/null || true)"
  want="$(printf '%s\n' "$sums" | awk '$2 ~ /rootfs\.tar\.xz$/ {print $1}' | head -1)"
  case "$want" in *[!0-9a-f]*|'') want="" ;; esac
  [ "${#want}" -eq 64 ] || want=""
  printf '%s' "$want"
}

# Install a verified rootfs tarball: proot-distro first, manual
# extraction fallback. Partial containers are cleaned on failure.
debian_install_tarball() { # <file>
  local file="$1" rootfs
  log "  Installing Debian rootfs tarball..."
  if timeout 600 proot-distro install --name debian "$file" && debian_ok; then
    return 0
  fi
  log "  proot-distro tarball install failed; manual rootfs extraction..."
  debian_cleanup_partial
  rootfs="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
  mkdir -p "$rootfs"
  if proot --link2symlink tar -xJf "$file" -C "$rootfs" 2>/dev/null || \
     tar -xJf "$file" -C "$rootfs"; then
    if debian_ok; then return 0; fi
  fi
  log "  Manual extraction did not produce a working Debian."
  debian_cleanup_partial
  return 1
}

# One LXC-layout source (official or mirror), direct.
# Checksum verification is fail-closed: no SHA256SUMS, no install.
debian_lxc_source() { # <label> <base_url>
  local label="$1" base="$2"
  local file="$STATE/debian-rootfs.tar.xz"
  local latest="" url="" html="" rc=0 attempt want got verified=0
  log "==> Debian source: $label"
  log "    $base/"
  for attempt in 1 2 3; do
    html="$(debian_fetch "$base/" 30)"; rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$html" ]; then
      latest="$(printf '%s' "$html" | lxc_parse_latest)"
      [ -n "$latest" ] && break
      log "  $label index fetched (attempt $attempt/3) but no build directory parsed."
    else
      log "  $label index fetch failed (attempt $attempt/3, curl exit $rc)."
    fi
    [ "$attempt" -lt 3 ] && sleep $((attempt * 2))
  done
  if [ -z "$latest" ]; then
    log "Source failed: $label (could not determine latest build)"
    return 1
  fi
  url="$base/$latest/rootfs.tar.xz"
  log "  $label latest build: $latest"
  log "  Rootfs URL: $url"
  # Resume only the same build (any mirror: the checksum
  # verifies the result); a newer build must not append to an old
  # partial file.
  if [ -f "$file.url" ]; then
    case "$(cat "$file.url" 2>/dev/null)" in
      */"$latest"/rootfs.tar.xz) ;;
      *) rm -f "$file" ;;
    esac
  fi
  printf '%s\n' "$url" > "$file.url" 2>/dev/null || true
  for attempt in 1 2; do
    verified=0
    if ! debian_download "$url" "$file"; then
      log "  $label download failed (attempt $attempt/2)."
      continue
    fi
    want="$(debian_sums_want "$base/$latest/SHA256SUMS")"
    if [ -z "$want" ] || ! command -v sha256sum >/dev/null 2>&1; then
      log "  Debian rootfs checksum unavailable; not trusting this download (fail-closed)."
      break
    fi
    got="$(sha256sum "$file" 2>/dev/null | cut -d' ' -f1)"
    if [ "$got" != "$want" ]; then
      log "  Debian rootfs checksum mismatch; discarding and retrying clean."
      rm -f "$file"
      continue
    fi
    log "  Debian rootfs checksum verified (SHA256SUMS)."
    verified=1
    if command -v xz >/dev/null 2>&1 && ! xz -t "$file" 2>/dev/null; then
      log "  Downloaded Debian rootfs is corrupt/incomplete; discarding it."
      rm -f "$file"
      verified=0
      continue
    fi
    break
  done
  if [ "$verified" != "1" ] || [ ! -s "$file" ]; then
    log "Source failed: $label (download/checksum)"
    return 1
  fi
  # Verified complete tarball: dropping the sidecar makes it the
  # offline Source 0 cache if install fails and the app is reopened.
  rm -f "$file.url"
  if debian_install_tarball "$file"; then
    log "Debian installed via $label. Verified rootfs tarball kept as offline cache."
    return 0
  fi
  log "Source failed: $label (install/extraction; verified tarball kept)"
  return 1
}

# One OCI registry source. Output is captured (still shown in the
# log) so an Unauthorized/private-image answer moves straight to the
# next source instead of retrying a ref this network cannot auth to.
debian_oci_source() { # <ref>
  local ref="$1" out rc=0
  log "==> Debian source: OCI $ref"
  debian_cleanup_partial
  out="$(mktemp "$STATE/.oci-install.XXXXXX" 2>/dev/null || echo "$STATE/.oci-install.$BASHPID")"
  timeout 300 proot-distro install --name debian "$ref" >"$out" 2>&1 || rc=$?
  cat "$out" 2>/dev/null || true
  if grep -qiE 'unauthorized|does not exist or is a private' "$out" 2>/dev/null; then
    log "  $ref is unauthorized/private on this network; next source (no retry)."
    rm -f "$out"
    debian_cleanup_partial
    return 1
  fi
  rm -f "$out"
  if [ "$rc" -eq 0 ] && debian_ok; then
    log "Debian installed via $ref."
    return 0
  fi
  log "Source failed: OCI $ref (exit $rc)"
  debian_cleanup_partial
  return 1
}

ensure_debian() {
  if debian_ok; then
    return 0
  fi
  # Was installed, now the rootfs is genuinely broken (no working
  # bash). Never delete it blindly on a normal launch, and never fake
  # a launch into it either: repair rebuilds, launch says so plainly.
  if [ -f "$STATE/installed" ]; then
    if [ "$MODE" = "repair" ] || [ "${OPENCODE_FORCE_REINSTALL:-0}" = "1" ]; then
      log "==> Debian rootfs broken; rebuilding it (project + vault kept)."
      mv -f "$STATE/installed" "$STATE/installed.broken-$(date +%s)" 2>/dev/null || \
        rm -f "$STATE/installed"
      # Tools lived in the rootfs being rebuilt: their markers must go
      # or inside.sh will skip reinstalling them forever.
      rm -f "$STATE/tools-installed" "$STATE/tools-v2-installed" \
            "$STATE/tools-v3-installed" "$STATE/dev-tools-installed" 2>/dev/null || true
    else
      log "ERROR: Debian rootfs is broken (was installed before)."
      log "Run: opencode-repair   (rebuilds Debian; project + vault are kept)"
      return 1
    fi
  fi
  # Partial/corrupt rootfs from a signal-9 kill: remove and reinstall.
  # Exact fixed paths only, asserted under $PREFIX.
  case "$PREFIX" in /data/*|"$HOME"/*|/tmp/*|/home/*) ;; *)
    log "Refusing rootfs cleanup: unexpected PREFIX=$PREFIX"; return 1 ;;
  esac
  if [ -d "$PREFIX/var/lib/proot-distro/containers/debian" ] || \
     [ -d "$PREFIX/var/lib/proot-distro/installed-rootfs/debian" ]; then
    log "==> Partial Debian install detected; cleaning it up..."
    timeout 120 proot-distro remove debian >/dev/null 2>&1 || true
    rm -rf "$PREFIX/var/lib/proot-distro/containers/debian" \
           "$PREFIX/var/lib/proot-distro/installed-rootfs/debian"
  fi
  # Source 0: cached rootfs tarball from a previous download (offline,
  # seconds). A .url sidecar means it is a partial download, not a
  # complete cache: skip to the resumable download chain.
  if [ -s "$STATE/debian-rootfs.tar.xz" ] && [ ! -f "$STATE/debian-rootfs.tar.xz.url" ]; then
    if command -v xz >/dev/null 2>&1 && ! xz -t "$STATE/debian-rootfs.tar.xz" 2>/dev/null; then
      log "Cached Debian rootfs is corrupt; discarding it."
      rm -f "$STATE/debian-rootfs.tar.xz"
    else
      log "==> Installing cached Debian rootfs (offline)..."
      if timeout 600 proot-distro install --name debian "$STATE/debian-rootfs.tar.xz" && debian_ok; then
        log "Cached Debian rootfs kept for future reinstalls (not deleted)."
        return 0
      fi
      timeout 120 proot-distro remove debian >/dev/null 2>&1 || true
      rm -rf "$PREFIX/var/lib/proot-distro/containers/debian"
      local rootfs0="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
      mkdir -p "$rootfs0"
      if proot --link2symlink tar -xJf "$STATE/debian-rootfs.tar.xz" -C "$rootfs0" 2>/dev/null || \
         tar -xJf "$STATE/debian-rootfs.tar.xz" -C "$rootfs0"; then
        if debian_ok; then log "Cached Debian rootfs kept for future reinstalls (not deleted)."; return 0; fi
      fi
      log "Cached rootfs failed; falling back to download chain..."
      rm -rf "$PREFIX/var/lib/proot-distro/containers/debian"
    fi
  fi
  log "==> Downloading Debian Linux (one time, ~95 MB)..."
  # Source order (audit 08, device-proven on a filtered network):
  # LXC official direct, TUNA LXC mirror direct (same bytes/hash,
  # independent CDN), then OCI registry mirrors: mirror.gcr.io,
  # public.ecr.aws, docker.io last. Plain debian/debian:12 refs are
  # broken here (Docker Hub anonymous auth blocked) and not attempted.
  # Multi-arch (v2.7.0): LXC arch follows the phone. arm64 for almost
  # every phone, amd64 for x86_64 emulators/Chromebooks. OpenCode has
  # no 32-bit build, so 32-bit devices stop here with a clear message.
  local lxc_arch
  case "$(uname -m 2>/dev/null)" in
    aarch64|arm64) lxc_arch="arm64" ;;
    x86_64|amd64) lxc_arch="amd64" ;;
    *)
      log "ERROR: this device is $(uname -m 2>/dev/null); OpenCode needs a 64-bit phone (arm64 or x86_64)."
      return 1 ;;
  esac
  local lxc_base="https://images.linuxcontainers.org/images/debian/bookworm/$lxc_arch/default"
  local tuna_base="https://mirrors.tuna.tsinghua.edu.cn/lxc-images/images/debian/bookworm/$lxc_arch/default"
  if debian_lxc_source "LXC direct" "$lxc_base"; then return 0; fi
  if debian_lxc_source "TUNA mirror direct" "$tuna_base"; then return 0; fi
  if debian_oci_source "mirror.gcr.io/library/debian:12"; then
    return 0
  fi
  if debian_oci_source "public.ecr.aws/docker/library/debian:12"; then
    return 0
  fi
  if debian_oci_source "docker.io/library/debian:12"; then
    return 0
  fi
  log "ERROR: every Debian download source failed:"
  log "  - LXC direct, TUNA mirror direct,"
  log "    mirror.gcr.io/library/debian:12,"
  log "    public.ecr.aws/docker/library/debian:12,"
  log "    docker.io/library/debian:12"
  log "Check your internet connection, then reopen the app; setup"
  log "resumes automatically and partial downloads are kept."
  debian_cleanup_partial
  return 1
}

preflight() {
  # Only install/launch modes are gated on free space; help/config/
  # disk/verify must always work, especially on a nearly full phone.
  case "$MODE" in
    auto|run|update|repair) ;;
    *) return 0 ;;
  esac
  # Free-space warning (first install needs ~2 GB).
  local avail_kb
  avail_kb="$(free_kb "$HOME")"
  if is_uint "$avail_kb" && [ "$avail_kb" -lt 2097152 ] && [ ! -f "$STATE/installed" ]; then
    echo "WARNING: less than 2 GB free. First install may fail; free some space."
    if [ "$avail_kb" -lt 1258291 ] && [ ! -f "$VAULT/system.tar.gz" ]; then
      echo "ERROR: less than 1.2 GB free; install cannot finish. Free space, then reopen."
      exit 1
    fi
  fi
}

# Removed in v2.3.0: the public-IP/Tor system (rotation, geo race,
# daemon, proxy) is gone; OpenCode launches direct. Legacy state is
# cleaned by cleanup_legacy_ip_system on launch.

doctor() {
  ui_title "Health" "doctor · versions, disk, battery, vault"
  echo "Android SDK: $(getprop ro.build.version.sdk 2>/dev/null)  device: $(getprop ro.product.model 2>/dev/null)"
  ui_kv "proot-distro" "$(command -v proot-distro || echo MISSING)"
  ui_kv "debian" "$(debian_ok && echo OK || echo 'missing/broken — run opencode-repair')"
  echo "opencode installed marker: $([ -f "$STATE/installed" ] && echo yes || echo no)"
  echo "project: $PROJECT $([ -d "$PROJECT/.git" ] && echo '(git)' || echo '')"
  ui_kv "free space" "$(df -h "$HOME" 2>/dev/null | awk 'NR==2{print $4}')"
  if curl -fsS --max-time 2 http://127.0.0.1:4096/ 2>/dev/null | grep -q 'shell-skeleton'; then
    ui_kv "web" "running · 127.0.0.1:4096 · auto-paired"
  elif [ -f "$STATE/web-ready" ]; then ui_kv "web" "starting/repairing"
  else ui_kv "web" "starts on open"; fi
  ui_kv "connection" "direct"
  if [ -f "$STATE/web-ready" ]; then
    ui_kv "web" "running · http://127.0.0.1:4096"
  elif [ -f "$STATE/web-url" ]; then
    ui_kv "web" "starting · http://127.0.0.1:4096"
  else
    ui_kv "web" "starts on open · http://127.0.0.1:4096"
  fi
  ui_kv "version" "$APP_VERSION"
  echo "config: $(config_valid "$STATE/config.env" && echo OK || echo CORRUPT)"
  ui_kv "vault" "$(vault_verify_cached && echo OK || echo 'no valid snapshot')"
  local pct; pct="$(battery_pct || true)"
  is_uint "$pct" && echo "battery: ${pct}%$(battery_charging && echo ' (charging)' || true)"
  # Clock skew breaks TLS in ways that look like network failure.
  local year; year="$(date +%Y)"
  if is_uint "$year" && { [ "$year" -lt 2024 ] || [ "$year" -gt 2100 ]; }; then
    echo "WARNING: device clock looks wrong ($(date '+%F %T')). Fix date/time"
    echo "         in Android settings; TLS fails with a wrong clock."
  fi
  echo
  echo "If you still get [Process completed (signal 9)], Android's phantom"
  echo "process killer is the cause. One-time fix (Android 14/15/16):"
  echo "  Settings > About phone > tap Build number 7x (enables Developer options)"
  echo "  Settings > Developer options > turn ON 'Disable child process restrictions'"
  echo "  Settings > Apps > OpenCode > Battery > Unrestricted"
}

vault_verify_cached() {
  # Full gzip+sha256 over multi-GB every doctor call is wasteful:
  # cache the verdict keyed by archive size+mtime.
  [ -f "$VAULT/system.tar.gz" ] || return 1
  local key cache="$STATE/vault-verify-cache"
  key="$(stat -c '%s-%Y' "$VAULT/system.tar.gz" 2>/dev/null)"
  if [ -n "$key" ] && [ "$(cat "$cache" 2>/dev/null)" = "$key OK" ]; then
    return 0
  fi
  if vault_verify "$VAULT/system.tar.gz" "$VAULT/system.sha256" 2>/dev/null; then
    [ -n "$key" ] && atomic_echo "$key OK" "$cache" || true
    return 0
  fi
  return 1
}

status_cmd() {
  ui_title "Status" "v$APP_VERSION · ~/opencodefiles · Debian"
  ui_kv "project" "$PROJECT"
  ui_kv "size" "$(timeout 10 du -sh "$PROJECT" 2>/dev/null | cut -f1) project"
  if command -v git >/dev/null 2>&1 && [ -d "$PROJECT/.git" ]; then
    ui_kv "git" "$(timeout 10 git -c core.fsmonitor= -C "$PROJECT" status --porcelain 2>/dev/null | wc -l) changed file(s)"
  fi
  if curl -fsS --max-time 2 http://127.0.0.1:4096/ 2>/dev/null | grep -q 'shell-skeleton'; then
    ui_kv "web" "running · 127.0.0.1:4096 · auto-paired"
  elif [ -f "$STATE/web-ready" ]; then ui_kv "web" "starting/repairing"
  else ui_kv "web" "starts on open"; fi
  ui_kv "connection" "direct"
  ui_kv "vault" "$([ -f "$VAULT/system.tar.gz" ] && echo "snapshot $(du -h "$VAULT/system.tar.gz" 2>/dev/null | cut -f1)" || echo "no snapshot yet")"
  ui_hint "opencode-web · opencode-health · opencode-disk · opencode-logs"
}

backup_cmd() {
  ui_title "Backup" "project tar.gz · secrets excluded"
  local dest_dir="/sdcard/opencode-backups" stamp file tmp
  mkdir -p "$dest_dir" 2>/dev/null || dest_dir="$HOME/opencode-backups"
  mkdir -p "$dest_dir" || { ui_err "Backup failed: cannot create $dest_dir"; return 1; }
  stamp="$(date +%Y%m%d-%H%M%S)"
  file="$dest_dir/opencodefiles-$stamp.tar.gz"
  tmp="$file.tmp.$BASHPID"
  rm -f "$tmp" 2>/dev/null || true
  ui_info "Saving $PROJECT"
  echo "(secret-pattern files excluded, best effort - still treat backups as private)"
  # Secrets and dependency caches never belong in a shareable backup.
  if tar --exclude='.git' --exclude='node_modules' --exclude='*/node_modules' \
       --exclude='.env' --exclude='.env.*' --exclude='*/.env' --exclude='*/.env.*' \
       --exclude='*.env' --exclude='*.pem' --exclude='*.key' \
       --exclude='*.p12' --exclude='*.pfx' --exclude='*.jks' --exclude='*.ppk' \
       --exclude='id_rsa*' --exclude='id_ed25519*' --exclude='id_ecdsa*' \
       --exclude='credentials*' --exclude='*secret*' --exclude='*.keystore' \
       --exclude='auth.json' --exclude='auth.json*' --exclude='web-password' --exclude='*/web-password' --exclude='web-pair-url' --exclude='*/web-pair-url' --exclude='service.json' --exclude='*/service.json' \
       --exclude='*/auth.json*' --exclude='*.jsonc.bak' \
       --exclude='.npmrc' --exclude='.netrc' \
       --exclude='.pypirc' --exclude='.git-credentials' --exclude='.envrc' \
       --exclude='.aws' --exclude='.ssh' --exclude='.gnupg' --exclude='.kube' \
       --exclude='.docker' --exclude='token*.json' \
       --exclude='*service-account*.json' --exclude='firebase-adminsdk*.json' \
       --exclude='opencode.json' --exclude='opencode.jsonc' \
       --exclude='opencode.json*.bak' --exclude='.opencode' \
       --exclude='__pycache__' \
       -czf "$tmp" -C "$HOME" opencodefiles 2>/dev/null && \
     gzip -t "$tmp" 2>/dev/null && mv -f "$tmp" "$file"; then
    if command -v sha256sum >/dev/null 2>&1; then
      local sum
      sum="$(sha256sum "$file" 2>/dev/null | cut -d' ' -f1)"
      case "$sum" in
        ????????????????????????????????????????????????????????????????)
          printf '%s  %s\n' "$sum" "$(basename "$file")" > "$file.sha256" 2>/dev/null || true ;;
      esac
    fi
    ls -lh "$file"
    prune_old_backups "$dest_dir" 'opencodefiles-*.tar.gz'
  else
    rm -f "$tmp"
    ui_err "Backup failed (disk full or storage not writable?)" "Nothing was overwritten."
    return 1
  fi
}

export_cmd() {
  ui_title "Export" "project zip to Downloads · no secrets/.git"
  # One-command shareable zip of the project in Downloads (no .git/secrets).
  local dest_dir="/sdcard/Download" stamp
  mkdir -p "$dest_dir" 2>/dev/null || dest_dir="$HOME/opencode-backups"
  mkdir -p "$dest_dir" || { echo "Export failed: cannot create $dest_dir"; return 1; }
  stamp="$(date +%Y%m%d-%H%M%S)"
  echo "(secret-pattern files excluded, best effort - still treat exports as private)"
  if command -v zip >/dev/null 2>&1; then
    local file="$dest_dir/opencodefiles-$stamp.zip"
    rm -f "$file.tmp.$BASHPID" 2>/dev/null || true
    ( cd "$HOME" && zip -qry "$file.tmp.$BASHPID" opencodefiles \
        -x 'opencodefiles/.git/*' '*/node_modules/*' \
           '*/.env' '*/.env.*' '*/*.env' '*/*.pem' '*/*.key' \
           '*/*.p12' '*/*.pfx' '*/*.jks' \
           '*/id_rsa*' '*/id_ed25519*' '*/id_ecdsa*' '*/credentials*' \
           '*/*secret*' '*/*.keystore' '*/auth.json' '*/auth.json*' \
           'opencodefiles/auth.json*' '*/.npmrc' \
           '*/.netrc' '*/.git-credentials' '*/opencode.json' \
           '*/opencode.jsonc' '*/opencode.json*' \
           '*/.opencode/*' 'opencodefiles/.opencode/*' ) && \
      mv -f "$file.tmp.$BASHPID" "$file" && ls -lh "$file" && return 0
    rm -f "$file.tmp.$BASHPID"
    echo "Export failed; try opencode-backup instead."
    return 1
  fi
  # zip lives inside Debian; the host falls back to it only when Debian
  # is actually installed (never trigger a download for an export).
  if ! command -v proot-distro >/dev/null 2>&1 || ! debian_ok; then
    echo "zip not on host and Debian not installed; use opencode-backup."
    return 1
  fi
  echo "zip not on host yet; exporting via Debian..."
  login_debian_retry export "$dest_dir" "$stamp"
}

prune_old_backups() { # keep newest 20 shareable backups per folder
  local dir="${1:-}" pat="${2:-}" f i=0
  [ -d "$dir" ] && [ -n "$pat" ] || return 0
  while IFS= read -r -d '' f; do
    f="${f#*$'\t'}"
    i=$((i + 1))
    [ "$i" -gt 20 ] && rm -f "$f" "$f.sha256" 2>/dev/null || true
  done < <(find "$dir" -maxdepth 1 -name "$pat" -printf '%T@\t%p\0' 2>/dev/null | sort -z -rn)
  return 0
}

clean_cmd() {
  # Reclaim disk without touching project, config, vault or history archives
  # younger than the disk-pressure prune in rotate_logs.
  local before after
  before="$(free_kb "$HOME")"
  ui_title "Clean" "reclaim caches · project and vault untouched"
  timeout 60 apt-get clean >/dev/null 2>&1 || true
  # Never delete through a symlinked cache dir.
  if [ -d "$HOME/.cache" ] && [ ! -L "$HOME/.cache" ]; then
    rm -rf "$HOME/.cache"/* 2>/dev/null || true
  fi
  find "$STATE" -maxdepth 1 -name '*.tmp.*' -mmin +60 -delete 2>/dev/null || true
  local lpid=""
  [ -f "$STATE/.lock-snapshot/pid" ] && lpid="$(cat "$STATE/.lock-snapshot/pid" 2>/dev/null || true)"
  if ! { is_uint "$lpid" && pid_is_ours "$lpid"; }; then
    find "$VAULT" -maxdepth 1 -name '*.tmp.*' -mmin +60 -delete 2>/dev/null || true
  fi
  local r
  for r in "$PREFIX/var/lib/proot-distro/containers/debian/rootfs" \
           "$PREFIX/var/lib/proot-distro/installed-rootfs/debian"; do
    rm -f "$r"/var/cache/apt/archives/*.deb 2>/dev/null || true
    if [ -d "$r/root/.cache" ] && [ ! -L "$r/root/.cache" ]; then
      rm -rf "$r"/root/.cache/* 2>/dev/null || true
    fi
  done
  rotate_logs
  after="$(free_kb "$HOME")"
  if is_uint "$before" && is_uint "$after"; then
    ui_ok "Freed $(( (after - before) / 1024 )) MB · free now $((after / 1024)) MB"
  fi
  ui_info "Project, vault, config and history were not touched."
}

write_state_json() {
  local proj vault stage="installed"
  proj="$(printf '%s' "$PROJECT" | sed 's/\\/\\\\/g;s/"/\\"/g')"
  vault="$(printf '%s' "$VAULT" | sed 's/\\/\\\\/g;s/"/\\"/g')"
  install_state_read 2>/dev/null && stage="$IS_STAGE"
  atomic_write "$STATE/state.json" <<EOF
{
  "app_version": "$APP_VERSION",
  "updated": "$(date '+%F %T')",
  "project": "$proj",
  "vault": "$vault",
  "stage": "$stage",
  "connection": "direct",
  "web": {"url": "http://127.0.0.1:4096", "ready": $([ -f "$STATE/web-ready" ] && echo true || echo false), "auth": "pair"},
  "free_kb": $(free_kb "$HOME" | grep -E '^[0-9]+$' || echo 0),
  "installed": $([ -f "$STATE/installed" ] && echo true || echo false)
}
EOF
}

ensure_gitignore_safety() {
  local gi="$PROJECT/.gitignore" pat
  # A planted symlink .gitignore -> ~/.bashrc must never be appended to.
  if [ -L "$gi" ]; then
    rm -f "$gi" 2>/dev/null || return 0
  fi
  touch "$gi" 2>/dev/null || return 0
  [ -f "$gi" ] && [ ! -L "$gi" ] || return 0
  for pat in '.env' '.env.*' '!.env.example' '*.env' '*.pem' '*.key' \
             '*.p12' '*.pfx' '*.jks' 'id_rsa*' 'id_ed25519*' 'id_ecdsa*' \
             'credentials*' '*secret*' '.npmrc' '.netrc' '.pypirc' \
             '.git-credentials' '.envrc' '.aws/' '.ssh/' '.gnupg/' \
             '.kube/' '.docker/' 'auth.json' 'auth.json*' 'token*.json' \
             'node_modules/' '__pycache__/' '*.log' '.DS_Store'; do
    grep -qxF "$pat" "$gi" 2>/dev/null || printf '%s\n' "$pat" >> "$gi"
  done
}

project_auto_commit() {
  [ "${AUTO_COMMIT:-1}" = "1" ] || return 0
  command -v git >/dev/null 2>&1 || return 0
  [ -d "$PROJECT/.git" ] || return 0
  # One project lock for commit + vault sync: checkpoint, exit path
  # and a second session can never race git index / tar publish.
  local _locked=0
  if command -v lock_acquire >/dev/null 2>&1; then
    lock_acquire project || return 0
    _locked=1
  fi
  # Hardened git: imported .git config/hooks must never execute here.
  local -a G=(git -c core.fsmonitor= -c core.hooksPath=/dev/null
              -c core.sshCommand= -c commit.gpgsign=false -C "$PROJECT")
  if [ -f "$PROJECT/.git/index.lock" ]; then
    local now mtime
    now="$(date +%s)"; mtime="$(stat -c %Y "$PROJECT/.git/index.lock" 2>/dev/null || echo "$now")"
    # Only clear a stale lock when no git process is alive at all.
    if is_uint "$mtime" && [ "${#mtime}" -le 10 ] && [ $((now - mtime)) -gt 120 ] && \
       ! { command -v pgrep >/dev/null 2>&1 && pgrep -x git >/dev/null 2>&1; }; then
      rm -f "$PROJECT/.git/index.lock"
    fi
  fi
  ensure_gitignore_safety
  if [ -n "$(timeout 60 "${G[@]}" status --porcelain 2>/dev/null)" ]; then
    "${G[@]}" config user.name >/dev/null 2>&1 || \
      "${G[@]}" config user.name "OpenCode CLI" 2>/dev/null || true
    "${G[@]}" config user.email >/dev/null 2>&1 || \
      "${G[@]}" config user.email "opencode@localhost" 2>/dev/null || true
    # Secrets and huge files are excluded BEFORE git add: unstaging
    # afterwards still leaves their content in .git objects forever.
    local excludes=(
      ':(exclude,glob)**/.env' ':(exclude,glob)**/.env.*'
      ':(exclude,glob)**/*.env' ':(exclude,glob)**/*.pem'
      ':(exclude,glob)**/*.key' ':(exclude,glob)**/*.p12'
      ':(exclude,glob)**/*.pfx' ':(exclude,glob)**/*.jks'
      ':(exclude,glob)**/id_rsa*' ':(exclude,glob)**/id_ed25519*'
      ':(exclude,glob)**/id_ecdsa*' ':(exclude,glob)**/credentials*'
      ':(exclude,glob)**/*secret*' ':(exclude,glob)**/*.keystore'
      ':(exclude,glob)**/auth.json' ':(exclude,glob)**/auth.json*'
      ':(exclude,glob)**/.npmrc'
      ':(exclude,glob)**/.netrc' ':(exclude,glob)**/.pypirc'
      ':(exclude,glob)**/.git-credentials' ':(exclude,glob)**/.envrc'
      ':(exclude,glob)**/.aws/**' ':(exclude,glob)**/.ssh/**'
      ':(exclude,glob)**/.gnupg/**' ':(exclude,glob)**/.kube/**'
      ':(exclude,glob)**/token*.json'
      ':(exclude,glob)**/node_modules/**'
    )
    local huge rel
    while IFS= read -r -d '' huge; do
      rel="${huge#$PROJECT/}"
      excludes+=(":(exclude,literal)$rel")
      log "Auto-commit skipped huge file (>50MB): $rel"
    done < <(find "$PROJECT" -type f -size +50M -not -path '*/.git/*' -print0 2>/dev/null)
    if ! timeout 120 "${G[@]}" add -A -- . "${excludes[@]}" >/dev/null 2>&1; then
      [ "$_locked" = "1" ] && lock_release project
      return 0
    fi
    # .env.example is documentation: allow it only when it holds no
    # token-shaped secret (a real key pasted into it stays out).
    if [ -f "$PROJECT/.env.example" ] && [ ! -L "$PROJECT/.env.example" ] && \
       ! grep -Eq 'sk-(ant-)?[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----' \
         "$PROJECT/.env.example" 2>/dev/null; then
      "${G[@]}" add -f -- .env.example >/dev/null 2>&1 || true
    fi
    # Content scan: token-shaped secrets in innocuously named files.
    local f
    while IFS= read -r -d '' f; do
      "${G[@]}" reset -q -- "$f" 2>/dev/null || true
      log "Auto-commit skipped file containing a token-shaped secret: $f"
    done < <("${G[@]}" diff --cached -G 'sk-(ant-)?[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|eyJ[A-Za-z0-9_-]{10,}\.eyJ|-----BEGIN [A-Z ]*PRIVATE KEY-----' \
               --name-only -z 2>/dev/null)
    # Filename gate as a second line of defence.
    while IFS= read -r -d '' f; do
      case "/$f" in
        */.env.example) ;;
        */.npmrc|*/.netrc|*/.pypirc|*/.git-credentials|*/.envrc|\
        */auth.json|*/auth.json*|*/.env|*/.env.*|*.pem|*.key|*.p12|*.pfx|*.jks)
          "${G[@]}" reset -q -- "$f" 2>/dev/null || true
          log "Auto-commit skipped secret-pattern file: $f" ;;
      esac
    done < <("${G[@]}" diff --cached --name-only -z 2>/dev/null)
    if ! "${G[@]}" diff --cached --quiet 2>/dev/null; then
      timeout 120 "${G[@]}" commit -q -m "auto: session backup $(date '+%F %T')" \
        >/dev/null 2>&1 && echo "📦 Project auto-committed to git."
    fi
  fi
  [ "$_locked" = "1" ] && lock_release project
  return 0
}

vault_auto_snapshot_if_due() {
  # Never snapshot a system that never finished installing over the
  # good vault copy.
  [ -f "$STATE/installed" ] || return 0
  local stamp="$STATE/vault-snapshot-at" last=0 now days="${VAULT_AUTO_SNAPSHOT_DAYS:-7}"
  is_small_uint "$days" || days=7
  [ "$days" -gt 0 ] || return 0
  vault_writable || return 0
  now="$(date +%s)"
  [ -f "$stamp" ] && last="$(cat "$stamp" 2>/dev/null || echo 0)"
  local attempt=0
  [ -f "$STATE/vault-snapshot-attempt" ] && \
    attempt="$(cat "$STATE/vault-snapshot-attempt" 2>/dev/null || echo 0)"
  if [ "$(age_since "$last")" -gt $((days * 86400)) ] && \
     [ "$(age_since "$attempt")" -gt 86400 ]; then
    atomic_echo "$now" "$STATE/vault-snapshot-attempt" || true
    # Defer heavy work on low battery (manual opencode-snapshot ignores this).
    local pct; pct="$(battery_pct || true)"
    if is_uint "$pct" && [ "$pct" -lt 20 ] && ! battery_charging; then
      log "Weekly vault snapshot deferred: battery ${pct}% and not charging."
      return 0
    fi
    local avail_kb; avail_kb="$(free_kb "$VAULT")"
    if is_uint "$avail_kb" && [ "$avail_kb" -lt 512000 ]; then
      log "Weekly vault snapshot deferred: low storage."
      return 0
    fi
    echo "🔐 Weekly hidden-vault snapshot running in background..."
    local self="$HOME/.opencode-apk/run.sh"
    [ -x "$self" ] || self="$0"
    spawn_detached "$STATE/vault-snapshot.log" "$self" snapshot || true
  fi
}



# ---------------- Extra backend commands (v2.2) ----------------

web_cmd() { # opencode-web status|restart|pair|logs (host-side, no proot)
  local sub="${1:-status}"
  case "$sub" in
    status)
      ui_title "OpenCode Web" "local server · 127.0.0.1:4096"
      if curl -fsS --max-time 3 http://127.0.0.1:4096/ 2>/dev/null | grep -q 'shell-skeleton'; then
        ui_kv "Server" "running · web shell answering"
      elif [ -f "$STATE/web-ready" ]; then
        ui_kv "Server" "starting/repairing"
      else
        ui_kv "Server" "not running (starts on open)"
      fi
      if [ -f "$STATE/web-ready" ]; then
        ui_kv "Ready" "$(tr '\n' ' ' < "$STATE/web-ready" 2>/dev/null)"
      fi
      ui_kv "Pairing" "automatic · refreshed every 4 min"
      ui_hint "opencode-web restart · opencode-web logs"
      ;;
    restart|pair)
      atomic_echo "$sub" "$STATE/web-repair-request" || return 1
      ui_ok "OpenCode Web $sub requested"
      ui_hint "The watchdog acts within seconds; reopen the app."
      ;;
    logs)
      ui_title "OpenCode Web logs" "backend only · no secrets"
      if [ -f "$STATE/web.log" ]; then ui_pretty_log "$STATE/web.log" 60
      else ui_info "No web log yet — open the app once."; fi
      ;;
    *)
      ui_err "Unknown: opencode-web $sub" "Use: status | restart | pair | logs"
      return 1 ;;
  esac
}

help_cmd() {
  ui_title "Commands" "everything runs in ~/opencodefiles · v$APP_VERSION"
  ui_kv "opencode / oc" "OpenCode Web (default, in WebView)"
  ui_kv "oc cli [args]" "OpenCode terminal TUI instead"
  ui_kv "linux" "Debian shell"
  ui_kv "opencode-web" "web server: status|restart|pair|logs"
  ui_kv "opencode-status" "fast status card (cached)"
  ui_kv "opencode-health" "doctor: disk, battery, vault"
  ui_kv "opencode-disk" "disk breakdown + clean hints"
  ui_kv "opencode-logs" "pretty log viewer [filter]"
  ui_kv "opencode-backup" "project tar.gz (no secrets)"
  ui_kv "opencode-export" "project zip to Downloads"
  ui_kv "opencode-import" "<file> restore project"
  ui_kv "opencode-restore" "project|system from hidden vault"
  ui_kv "opencode-snapshot" "refresh hidden vault now"
  ui_kv "opencode-verify" "verify vault + project archives"
  ui_kv "opencode-clean" "reclaim cache disk space"
  ui_kv "opencode-config" "[get KEY | set KEY VALUE]"
  ui_kv "opencode-tools" "full dev pack in Debian"
  ui_kv "opencode-update" "update OpenCode + upgrades"
  ui_kv "opencode-repair" "deep self-repair"
  ui_hint "Config: UPDATE_CHECK VAULT_ENABLED UI_ENABLED AUTO_COMMIT UI_REDUCED_MOTION"
}

disk_cmd() {
  ui_title "Disk" "usage breakdown · reclaim with opencode-clean"
  ui_kv "free" "$(df -h "$HOME" 2>/dev/null | tail -1 | awk '{print $4 " of " $2 " (" $5 " used)"}')"
  local d
  for d in "$PROJECT" "$PROJECT/.git" "$PROJECT/node_modules" \
           "$PREFIX/var/lib/proot-distro" "$HOME/.cache" \
           "$STATE/history-archive" "$VAULT"; do
    [ -e "$d" ] && ui_kv "$(du -sh "$d" 2>/dev/null | cut -f1)" "$d"
  done
  ui_hint "Reclaim caches safely: opencode-clean"
}

config_cmd() {
  case "${1:-}" in
    ""|show)
      ui_title "Config" "~/.opencode-apk/config.env"
      local _k
      for _k in $CONFIG_KEYS; do ui_kv "$_k" "${!_k:-}"; done
      ui_info "Removed in v2.3.0 (ignored): $REMOVED_CONFIG_KEYS"
      ui_hint "Change: opencode-config set KEY VALUE" ;;
    get)
      case " $CONFIG_KEYS " in
        *" ${2:-} "*) printf '%s\n' "${!2:-}" ;;
        *)
          case " $REMOVED_CONFIG_KEYS " in
            *" ${2:-} "*) ui_warn "${2:-} was removed in v2.3.0 and is ignored" ;;
            *) ui_err "Unknown key: ${2:-}" "Keys: $CONFIG_KEYS"; return 1 ;;
          esac ;;
      esac ;;
    set)
      local key="${2:-}" val="${3:-}"
      case " $CONFIG_KEYS " in
        *" $key "*) ;;
        *)
          case " $REMOVED_CONFIG_KEYS " in
            *" $key "*) ui_warn "$key was removed in v2.3.0 and is ignored"; return 0 ;;
            *) ui_err "Unknown key: $key" "Keys: $CONFIG_KEYS"; return 1 ;;
          esac ;;
      esac
      case "$val" in
        ''|*[!A-Za-z0-9_.-]*) echo "Invalid value: $val"; return 1 ;;
      esac
      case "$key" in
        UPDATE_CHECK|VAULT_ENABLED|UI_ENABLED|AUTO_COMMIT|UI_REDUCED_MOTION)
          case "$val" in
            0|false|False|FALSE|no|off) val=0 ;;
            1|true|True|TRUE|yes|on) val=1 ;;
            *) echo "$key must be 0 or 1"; return 1 ;;
          esac ;;
        VAULT_AUTO_SNAPSHOT_DAYS)
          is_small_uint "$val" && [ "$val" -le 365 ] || {
            echo "$key must be 0..365"; return 1; } ;;
      esac
      # A missing config.env must become a full default file first,
      # not a one-key file the next load has to backfill.
      [ -f "$STATE/config.env" ] || write_default_config || true
      local tmp="$STATE/config.env.tmp.$BASHPID"
      rm -f "$tmp" 2>/dev/null || true
      # noclobber-create the tmp: a planted symlink at the predictable
      # tmp path must never be followed by the grep/printf below.
      if ! ( set -C; : > "$tmp" ) 2>/dev/null || [ -L "$tmp" ]; then
        rm -f "$tmp" 2>/dev/null || true
        echo "Config update failed; nothing changed."; return 1
      fi
      # Remove spaced variants too, or the duplicate-key check would
      # later declare the whole config corrupt and reset it.
      grep -vE "^[[:space:]]*$key=" "$STATE/config.env" >> "$tmp" 2>/dev/null || true
      [ -L "$tmp" ] && { rm -f "$tmp"; echo "Config update failed; nothing changed."; return 1; }
      printf '%s=%s\n' "$key" "$val" >> "$tmp"
      chmod 600 "$tmp" 2>/dev/null || true
      if config_valid "$tmp" && mv -f "$tmp" "$STATE/config.env"; then
        ui_ok "$key = $val saved"
      else
        rm -f "$tmp"; echo "Config update failed; nothing changed."; return 1
      fi ;;
    *) ui_err "Usage: opencode-config [get KEY | set KEY VALUE]"; return 1 ;;
  esac
}

verify_cmd() {
  local rc=0
  ui_title "Verify" "vault + project archives · gzip + sha256"
  if [ -f "$VAULT/system.tar.gz" ]; then
    if vault_verify "$VAULT/system.tar.gz" "$VAULT/system.sha256"; then
      ui_ok "System snapshot verified"
    else
      ui_err "System snapshot failed" "Run opencode-snapshot to replace it."; rc=1
    fi
  else
    ui_info "System snapshot: none yet (opencode-snapshot)"
  fi
  if [ -f "$VAULT/project.tar.gz" ]; then
    if vault_verify "$VAULT/project.tar.gz" "$VAULT/project.sha256"; then
      ui_ok "Project archive verified"
    else
      ui_err "Project archive failed" "Run opencode-backup for a fresh copy."; rc=1
    fi
  else
    ui_info "Project archive: none yet"
  fi
  ui_kv "config" "$(config_valid "$STATE/config.env" && echo OK || echo CORRUPT)"
  return "$rc"
}

restore_cmd() {
  ui_title "Restore" "from hidden vault"
  case "${1:-}" in
    project)
      [ -f "$VAULT/project.tar.gz" ] || { echo "No project archive in vault."; return 1; }
      vault_verify "$VAULT/project.tar.gz" "$VAULT/project.sha256" || { echo "Project archive damaged."; return 1; }
      tar_members_safe "$VAULT/project.tar.gz" || { echo "Project archive has unsafe paths."; return 1; }
      lock_acquire project || { echo "Project is in use by another session."; return 1; }
      local rc=1
      if [ -d "$PROJECT" ] && [ -n "$(ls -A "$PROJECT" 2>/dev/null)" ]; then
        if cp -a "$PROJECT" "$HOME/opencodefiles.pre-restore-$(date +%Y%m%d%H%M%S)"; then
          echo "Current project kept as opencodefiles.pre-restore-*"
        else
          echo "Could not back up current project; restore aborted."
          lock_release project
          return 1
        fi
      fi
      if tar --no-same-owner --no-same-permissions -xzf "$VAULT/project.tar.gz" -C "$HOME"; then
        sanitize_project_git
        echo "Project restored from vault."
        rc=0
      fi
      lock_release project
      return "$rc" ;;
    system)
      echo "Restoring full system snapshot over current install..."
      # Never extract over a live snapshot: stop legacy processes first.
      if ! lock_acquire snapshot; then
        echo "A vault snapshot is running; try again in a minute."
        return 1
      fi
      cleanup_legacy_ip_system
      local rc=1
      if vault_restore; then
        project_restore_from_vault
        echo "System restored. Reopen the app."
        rc=0
      else
        echo "System restore failed (see opencode-verify)."
      fi
      lock_release snapshot
      return "$rc" ;;
    *) echo "Usage: opencode-restore project|system"; return 1 ;;
  esac
}

import_cmd() {
  ui_title "Import" "project from backup archive"
  local file="${1:-}"
  [ -n "$file" ] || { echo "Usage: opencode-import <file.zip|file.tar.gz>"; return 1; }
  [ -f "$file" ] || file="/sdcard/Download/$file"
  [ -f "$file" ] || { echo "File not found: $1"; return 1; }
  local stage="$STATE/import-stage.$BASHPID"
  rm -rf "$stage" 2>/dev/null || true
  mkdir -p "$stage" || return 1
  # Pre-check the UNCOMPRESSED size from the archive listing BEFORE
  # extracting: a zip/tar bomb must be refused before it fills the
  # disk, not measured after extraction. Listing failure = refuse.
  local uncomp_bytes="" entry_count="" avail_kb_pre=""
  avail_kb_pre="$(free_kb "$HOME")"
  case "$file" in
    *.zip)
      command -v unzip >/dev/null 2>&1 || { echo "unzip missing; run opencode-tools."; rm -rf "$stage"; return 1; }
      if unzip -Z1 "$file" 2>/dev/null | grep -Eq '^/|(^|/)\.\.(/|$)'; then
        echo "Archive has unsafe paths; refusing."; rm -rf "$stage"; return 1
      fi
      entry_count="$(unzip -Z1 "$file" 2>/dev/null | wc -l)"
      uncomp_bytes="$(unzip -l "$file" 2>/dev/null | \
        awk '$2 ~ /^[0-9][0-9][0-9][0-9]-/ && $1 ~ /^[0-9]+$/ {sum += $1}
             $3 == "files" && $1 ~ /^[0-9]+$/ {total = $1}
             END {print (sum > 0 ? sum : total + 0)}')" ;;
    *.tar.gz|*.tgz)
      tar_members_safe "$file" || { echo "Archive has unsafe paths; refusing."; rm -rf "$stage"; return 1; }
      entry_count="$(tar -tzf "$file" 2>/dev/null | wc -l)"
      uncomp_bytes="$(tar -tvzf "$file" 2>/dev/null | \
        awk '$3 ~ /^[0-9]+$/ {sum += $3} END {print sum+0}')" ;;
    *) echo "Only .zip and .tar.gz backups are supported."; rm -rf "$stage"; return 1 ;;
  esac
  entry_count="$(printf '%s' "$entry_count" | tr -cd '0-9')"
  if ! is_uint "$uncomp_bytes" || ! is_uint "$entry_count"; then
    echo "Import aborted: could not read archive listing (corrupt archive?)."
    rm -rf "$stage"; return 1
  fi
  if [ "$entry_count" -gt 1000000 ]; then
    echo "Import aborted: archive has $entry_count entries (limit 1000000)."
    rm -rf "$stage"; return 1
  fi
  if is_uint "$avail_kb_pre" && [ $((uncomp_bytes / 1024)) -gt "$avail_kb_pre" ]; then
    echo "Import aborted: uncompressed size ($((uncomp_bytes / 1048576)) MB) exceeds free space."
    rm -rf "$stage"; return 1
  fi
  case "$file" in
    *.zip)
      unzip -q "$file" -d "$stage" || { rm -rf "$stage"; echo "Import failed."; return 1; } ;;
    *.tar.gz|*.tgz)
      tar --no-same-owner --no-same-permissions -xzf "$file" -C "$stage" || { rm -rf "$stage"; echo "Import failed."; return 1; } ;;
  esac
  # Validate the staged tree: drop symlinks escaping the stage (zip
  # symlink entries are the classic zip-slip), cap total size.
  local link target
  while IFS= read -r -d '' link; do
    target="$(readlink "$link" 2>/dev/null || true)"
    case "$target" in
      /*|..|../*|*/../*|*/..)
        log "Import: removing escaping symlink ${link#$stage/} -> $target"
        rm -f "$link" ;;
    esac
  done < <(find "$stage" -type l -print0 2>/dev/null)
  # .git regular files/symlinks anywhere in the import are gitdir
  # pointers to outside dirs (external hooks/config on next git run
  # in that folder). Real .git directories are kept and sanitized.
  local gitptr
  while IFS= read -r -d '' gitptr; do
    log "Import: removing .git pointer file ${gitptr#$stage/}"
    rm -f "$gitptr" 2>/dev/null || true
  done < <(find "$stage" -name .git \( -type f -o -type l \) -print0 2>/dev/null)
  local stage_kb avail_kb
  stage_kb="$(du -sk "$stage" 2>/dev/null | cut -f1)"
  avail_kb="$(free_kb "$HOME")"
  if is_uint "$stage_kb" && is_uint "$avail_kb" && [ "$stage_kb" -gt "$avail_kb" ]; then
    echo "Import aborted: archive is larger than free space."
    rm -rf "$stage"; return 1
  fi
  local src="$stage"
  [ -d "$stage/opencodefiles" ] && src="$stage/opencodefiles"
  lock_acquire project || { echo "Project is in use by another session."; rm -rf "$stage"; return 1; }
  if [ -d "$PROJECT" ] && [ -n "$(ls -A "$PROJECT" 2>/dev/null)" ]; then
    if ! cp -a "$PROJECT" "$HOME/opencodefiles.pre-import-$(date +%Y%m%d%H%M%S)"; then
      lock_release project; rm -rf "$stage"; return 1
    fi
    echo "Current project kept as opencodefiles.pre-import-*"
  fi
  mkdir -p "$PROJECT"
  if ! cp -a "$src"/. "$PROJECT"/ 2>/dev/null; then
    lock_release project; rm -rf "$stage"; echo "Import copy failed."; return 1
  fi
  sanitize_project_git
  lock_release project
  rm -rf "$stage"
  echo "Imported into $PROJECT"
}

search_history_cmd() {
  ui_title "Search history" "${1:-}"
  [ -n "${1:-}" ] || { ui_err "Usage: opencode-search-history <text>"; return 1; }
  local term="$*"
  # Strip terminal escape/control sequences from stored history.
  [ -f "$HOME/session-history.log" ] && \
    grep -n -i -F -- "$term" "$HOME/session-history.log" 2>/dev/null | tail -50 | \
    tr -d '\000-\010\013-\037\177'
  local arc
  for arc in "$STATE"/history-archive/*.gz; do
    [ -f "$arc" ] || continue
    gzip -dc "$arc" 2>/dev/null | grep -i -F -- "$term" | tail -20 | \
      tr -d '\000-\010\013-\037\177' | sed "s|^|[$(basename "$arc")] |"
  done
  return 0
}

# ---------------- Self-healing (auto fail-fix) ----------------
rotate_logs() {
  lock_acquire rotate-logs || return 0
  rotate_logs_inner
  lock_release rotate-logs
}

rotate_logs_inner() {
  # Copy-truncate, never rename: tmux pipe-pane holds session-history.log
  # open in append mode, so renaming it (old behaviour) silently sent all
  # new history to a deleted inode. History is archived compressed
  # (nothing is thrown away) and only pruned under real disk pressure.
  local f size limit archive_dir="$STATE/history-archive"
  for f in "$STATE/install.log" "$STATE/backend.log" \
           "$HOME/session-history.log"; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    size="$(stat -c%s "$f" 2>/dev/null || echo 0)"
    is_uint "$size" || continue
    limit=10485760
    [ "$f" = "$HOME/session-history.log" ] && limit=52428800
    if [ "$size" -gt "$limit" ]; then
      if [ "$f" = "$HOME/session-history.log" ]; then
        mkdir -p "$archive_dir" 2>/dev/null || true
        local arc="$archive_dir/session-history-$(date +%Y%m%d-%H%M%S)-$BASHPID.log.gz"
        # Archive only the captured prefix; bytes appended by the live
        # tmux pipe while gzip runs are preserved, not truncated away.
        if head -c "$size" "$f" 2>/dev/null | gzip -c > "$arc.tmp.$BASHPID" 2>/dev/null && mv -f "$arc.tmp.$BASHPID" "$arc"; then
          tail -c "+$((size + 1))" "$f" > "$f.keep.$BASHPID" 2>/dev/null && \
            cat "$f.keep.$BASHPID" > "$f" && rm -f "$f.keep.$BASHPID"
          log "Session history archived compressed: $arc"
        else
          rm -f "$arc.tmp.$BASHPID"
          # Archive failed (disk?): keep the newest 5MB rather than fill disk.
          tail -c 5242880 "$f" > "$f.keep.$BASHPID" 2>/dev/null && \
            cat "$f.keep.$BASHPID" > "$f" && rm -f "$f.keep.$BASHPID"
        fi
      else
        tail -c 5242880 "$f" > "$f.keep.$BASHPID" 2>/dev/null && \
          cat "$f.keep.$BASHPID" > "$f" && rm -f "$f.keep.$BASHPID"
      fi
    fi
  done
  # Disk-pressure prune: oldest history archives first, only below 500MB free.
  local avail; avail="$(free_kb "$HOME")"
  if is_uint "$avail" && [ "$avail" -lt 512000 ] && [ -d "$archive_dir" ]; then
    local old
    while IFS= read -r -d '' old; do
      old="${old#*$'\t'}"
      avail="$(free_kb "$HOME")"
      is_uint "$avail" && [ "$avail" -ge 512000 ] && break
      rm -f "$old"
      log "Disk pressure: pruned oldest history archive $old"
    done < <(find "$archive_dir" -maxdepth 1 -name '*.gz' -printf '%T@\t%p\0' 2>/dev/null | sort -z -n)
  fi
}

auto_repair_fast() {
  # Read-only modes must be fast and must not mutate live state:
  # no log rotation, no lock sweep, no proxy/resolv.conf rewrites.
  case "$MODE" in
    help|status|disk|config|logs|verify|search-history|doctor|health|vault)
      return 0 ;;
  esac
  # Runs on every launch; cheap checks only, fixes silently.
  rotate_logs
  cleanup_legacy_ip_system
  # Stale lock dirs whose owner is dead (only when older than 60s, so
  # a just-started owner is never swept; never our own locks).
  local ld lpid lmtime lage
  for ld in "$STATE"/.lock-*; do
    [ -d "$ld" ] && [ ! -L "$ld" ] || continue
    lpid="$(cat "$ld/pid" 2>/dev/null || true)"; lpid="${lpid%% *}"
    [ "$lpid" = "$BASHPID" ] && continue
    [ "$ld" = "$STATE/.lock-launch" ] && [ "$LAUNCH_LOCK_HELD" = "1" ] && continue
    lmtime="$(stat -c %Y "$ld" 2>/dev/null || echo 0)"
    lage="$(age_since "$lmtime")"
    [ "$lage" -gt 60 ] || continue
    if is_uint "$lpid" && ! pid_is_ours "$lpid" && \
       ! pid_is "$lpid" "inside.sh"; then
      rm -rf "$ld"
    elif [ -z "$lpid" ] && [ "$lage" -gt 3600 ]; then
      rm -rf "$ld"
    fi
  done
  # Leftover temp files from killed atomic writes / snapshots
  find "$STATE" -maxdepth 1 -name '*.tmp.*' -mmin +60 -delete 2>/dev/null || true
  find "$STATE" -maxdepth 1 -name '*.keep.*' -mmin +60 -delete 2>/dev/null || true
  # Prune accumulated recovery copies (keep newest 2) and bad configs (3)
  local d i
  i=0
  while IFS= read -r -d '' d; do
    d="${d#*$'\t'}"; i=$((i + 1))
    [ "$i" -gt 2 ] && rm -rf "$d" 2>/dev/null || true
  done < <(find "$HOME" -maxdepth 1 -type d \( -name 'opencodefiles.pre-restore-*' \
             -o -name 'opencodefiles.pre-import-*' \) -printf '%T@\t%p\0' 2>/dev/null | sort -z -rn)
  i=0
  while IFS= read -r -d '' d; do
    d="${d#*$'\t'}"; i=$((i + 1))
    [ "$i" -gt 3 ] && rm -rf "$d" 2>/dev/null || true
  done < <(find "$STATE" -maxdepth 1 -name 'config.env.bad-*' -printf '%T@\t%p\0' 2>/dev/null | sort -z -rn)
  # Project always exists; gitignore safety entries always present
  mkdir -p "$PROJECT" "$STATE" 2>/dev/null || true
  [ -d "$PROJECT/.git" ] && ensure_gitignore_safety
  # Debian DNS: repair only a missing/empty resolv.conf, never write
  # through a symlink, never clobber an intentional configuration.
  local r
  for r in "$PREFIX/var/lib/proot-distro/containers/debian/rootfs" \
           "$PREFIX/var/lib/proot-distro/installed-rootfs/debian"; do
    if [ -d "$r/etc" ] && [ ! -L "$r/etc/resolv.conf" ] && \
       { [ ! -s "$r/etc/resolv.conf" ] || \
         ! grep -Eq '^nameserver[[:space:]]+([0-9]{1,3}\.){3}[0-9]{1,3}|^nameserver[[:space:]]+[0-9a-fA-F:]*:[0-9a-fA-F:]+' "$r/etc/resolv.conf" 2>/dev/null; }; then
      printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\nnameserver 9.9.9.9\noptions timeout:2 attempts:2 rotate\n' \
        > "$r/etc/resolv.conf" 2>/dev/null || true
    fi
  done
  # Timezone for Debian: inside.sh reads $STATE/timezone but nothing
  # wrote it, so the guest stayed UTC. Persist Android's zone name.
  if command -v getprop >/dev/null 2>&1; then
    local _tz; _tz="$(getprop persist.sys.timezone 2>/dev/null | tr -d '\r\n')"
    case "$_tz" in
      ''|*[!A-Za-z0-9/_+-]*|/*|*..*) ;;
      *) [ "$(cat "$STATE/timezone" 2>/dev/null || true)" = "$_tz" ] || \
           atomic_echo "$_tz" "$STATE/timezone" || true ;;
    esac
  fi
  # Config sanity (load_config already restored it if corrupt)
  config_valid "$STATE/config.env" || load_config
  # Low-disk early warning in the log (never blocks opening OpenCode)
  local avail; avail="$(free_kb "$HOME")"
  if is_uint "$avail" && [ "$avail" -lt 512000 ]; then
    log "WARNING: less than 500MB free. Run opencode-clean."
  fi
}

wait_online() {
  local i
  for i in $(seq 1 10); do
    curl -q -fsS --proto '=https' --proto-redir '=https' --max-time 3 -o /dev/null https://packages-cf.termux.dev 2>/dev/null && return 0
    curl -q -fsS --proto '=https' --proto-redir '=https' --max-time 3 -o /dev/null https://deb.debian.org 2>/dev/null && return 0
    sleep 2
  done
  return 1
}

deep_repair() {
  ui_title "Repair" "deep self-repair · 7 steps"
  local rc=0
  auto_repair_fast
  ui_row "◆" "Step 1/7 · Waiting for network..."
  wait_online && echo "  online" || echo "  WARNING: no network detected"
  ui_row "◆" "Step 2/7 · Repairing Termux packages (dpkg/apt)..."
  repair_dpkg 2>/dev/null || true
  ensure_termux_packages || rc=1
  ui_row "◆" "Step 3/7 · Checking Debian..."
  # In repair mode ensure_debian rebuilds a broken rootfs instead of
  # declaring it OK; a failure here is a real repair failure.
  if ensure_debian && debian_ok; then
    echo "  Debian OK"
  else
    echo "  Debian FAILED"
    rc=1
  fi
  ui_row "◆" "Step 4/7 · Checking OpenCode..."
  if debian_ok && login_debian version >/dev/null 2>&1; then
    echo "  OpenCode OK: $(login_debian version 2>/dev/null | head -1)"
  elif debian_ok; then
    echo "  Reinstalling OpenCode..."
    login_debian_retry install-opencode || rc=1
    login_debian version >/dev/null 2>&1 || rc=1
  else
    rc=1
  fi
  ui_row "◆" "Step 5/7 · Cleaning legacy network state..."
  cleanup_legacy_ip_system
  echo "  Direct connection; nothing to restart."
  ui_row "◆" "Step 6/7 · Cleaning caches..."
  timeout 60 apt-get clean >/dev/null 2>&1 || true
  if [ -d "$HOME/.cache" ] && [ ! -L "$HOME/.cache" ]; then
    rm -rf "$HOME/.cache"/* 2>/dev/null || true
  fi
  ui_row "◆" "Step 7/7 · Refreshing hidden vault snapshot..."
  if [ "$rc" -eq 0 ] && debian_ok; then
    vault_writable && vault_snapshot || echo "  vault not writable (grant storage permission)"
  else
    echo "  skipped: not snapshotting a broken system over the good vault"
  fi
  if debian_ok && login_debian version >/dev/null 2>&1; then
    touch "$STATE/installed"
  else
    echo "  WARNING: install still incomplete; reopening the app resumes setup."
    rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    echo "Repair complete. Run: opencode"
  else
    echo "Repair INCOMPLETE (see above). Check internet, then run opencode-repair again."
  fi
  return "$rc"
}


login_debian() {
  # Cache proot-distro capability probe (was 2 fork/execs per login).
  # Every option actually passed is probed; the cache key includes
  # binary size+mtime and the app version, so upgrades re-probe.
  local cache="$STATE/proot-login-opts" stamp shared
  local -a kernel_opt=() tmp_opt=() work_opt=()
  stamp="$(stat -c '%Y-%s' "$(command -v proot-distro 2>/dev/null)" 2>/dev/null || echo 0)-$APP_VERSION"
  if [ -f "$cache" ] && [ "$(head -1 "$cache" 2>/dev/null)" = "$stamp" ]; then
    shared="$(sed -n 2p "$cache")"
    case "$shared" in --shared-home|--termux-home) ;; *) shared="--shared-home" ;; esac
    [ "$(sed -n 3p "$cache")" = "kernel" ] && kernel_opt=(--kernel "6.17.0-PRoot-Distro")
    [ "$(sed -n 4p "$cache")" = "shared-tmp" ] && tmp_opt=(--shared-tmp)
    [ "$(sed -n 5p "$cache")" = "work-dir" ] && work_opt=(--work-dir /root/opencodefiles)
  else
    local help_out kflag="nokernel" tflag="notmp" wflag="nowork"
    help_out="$(timeout 15 proot-distro login --help 2>&1 || true)"
    shared="--shared-home"
    printf '%s' "$help_out" | grep -q -- '--shared-home' || shared="--termux-home"
    if printf '%s' "$help_out" | grep -q -- '--kernel'; then
      kernel_opt=(--kernel "6.17.0-PRoot-Distro"); kflag="kernel"
    fi
    if printf '%s' "$help_out" | grep -q -- '--shared-tmp'; then
      tmp_opt=(--shared-tmp); tflag="shared-tmp"
    fi
    if printf '%s' "$help_out" | grep -q -- '--work-dir'; then
      work_opt=(--work-dir /root/opencodefiles); wflag="work-dir"
    fi
    printf '%s\n%s\n%s\n%s\n%s\n' "$stamp" "$shared" "$kflag" "$tflag" "$wflag" | \
      atomic_write "$cache" || true
  fi
  if [ "$shared" = "--termux-home" ]; then
    # Old proot-distro without --shared-home: inside.sh must exist
    # inside the rootfs, or login fails before it ever starts.
    local r rootfs=""
    for r in "$PREFIX/var/lib/proot-distro/containers/debian/rootfs" \
             "$PREFIX/var/lib/proot-distro/installed-rootfs/debian"; do
      [ -d "$r/root" ] && rootfs="$r" && break
    done
    if [ -n "$rootfs" ]; then
      mkdir -p "$rootfs/root/.opencode-apk" "$rootfs/root/opencodefiles" 2>/dev/null || true
      cp -f "$STATE/inside.sh" "$rootfs/root/.opencode-apk/inside.sh" 2>/dev/null || true
      cp -f "$STATE/config.env" "$rootfs/root/.opencode-apk/config.env" 2>/dev/null || true
      rm -f "$rootfs/root/.opencode-apk/proxy.env" 2>/dev/null || true
    fi
    if [ -z "$rootfs" ] || [ ! -f "$rootfs/root/.opencode-apk/inside.sh" ]; then
      echo "ERROR: proot-distro is too old (no --shared-home)."
      echo "Update it with: pkg upgrade proot-distro"
      return 1
    fi
  fi
  # Probes/installs are time-boxed so a hung proot can never hang
  # launch forever; interactive run/shell sessions are not.
  local tmo=0
  case "${1:-}" in
    version) tmo=60 ;;
    init-project) tmo=180 ;;
    export) tmo=600 ;;
    install-tools|install-opencode|tools|update) tmo=1800 ;;
  esac
  if [ "$tmo" -gt 0 ]; then
    timeout "$tmo" proot-distro login debian "$shared" "${tmp_opt[@]}" \
      "${kernel_opt[@]}" "${work_opt[@]}" \
      -- /bin/bash /root/.opencode-apk/inside.sh "$@"
  else
    proot-distro login debian "$shared" "${tmp_opt[@]}" \
      "${kernel_opt[@]}" "${work_opt[@]}" \
      -- /bin/bash /root/.opencode-apk/inside.sh "$@"
  fi
}
mark_direct_ok() {
  # inside.sh cannot see our env (proot strips it): a fresh marker
  # file is the direct-launch signal (honored only when <300s old).
  # OpenCode always launches direct since v2.3.0.
  atomic_echo "$(date +%s)" "$STATE/direct-ok" || true
}
spawn_checkpoint_work() { # spawn_checkpoint_work <quiet|visible>; sets CKPT_PID
  # Run commit+sync detached (own session when a setsid method is
  # available) so the time-box can kill the whole process group --
  # tar/gzip and git children included -- instead of orphaning
  # grandchildren (M9); kill_tree's descendant walk covers the
  # nohup fallback. Re-invoking self as checkpoint-work keeps all
  # functions/config identical.
  local self="$HOME/.opencode-apk/run.sh"
  [ -x "$self" ] || self="$0"
  if [ -f "$self" ]; then
    # Via $BASH explicitly: no dependence on exec bit / shebang.
    if [ "${1:-quiet}" = "visible" ]; then
      spawn_detached - "${BASH:-bash}" "$self" checkpoint-work || true
    else
      spawn_detached /dev/null "${BASH:-bash}" "$self" checkpoint-work || true
    fi
    CKPT_PID="$DETACHED_PID"
    # Callers kill -0/wait on CKPT_PID: never hand back empty.
    is_uint "$CKPT_PID" || CKPT_PID="$BASHPID"
  elif [ "${1:-quiet}" = "visible" ]; then
    ( project_auto_commit; project_sync_to_vault ) &
    CKPT_PID=$!
  else
    ( project_auto_commit >/dev/null 2>&1; project_sync_to_vault >/dev/null 2>&1 ) &
    CKPT_PID=$!
  fi
}
login_debian_retry() {
  # run/shell are NEVER retried: a nonzero exit there is OpenCode or
  # the user's shell exiting, and relaunching it is the v2.2 bug.
  case "${1:-}" in
    run|shell) login_debian "$@"; return $? ;;
  esac
  rm -f "$STATE/.inside-started" 2>/dev/null || true
  local rc=0
  login_debian "$@" || rc=$?
  # Retry once only when proot itself rejected the options (argparse
  # rc=2 / exec failure 126-127) and inside.sh never started: a fresh
  # capability probe can actually fix that. Install failures (rc=1)
  # are not retried into a second multi-minute run.
  if { [ "$rc" -eq 2 ] || [ "$rc" -ge 126 ]; } && \
     [ ! -f "$STATE/.inside-started" ]; then
    rm -f "$STATE/proot-login-opts" 2>/dev/null || true
    login_debian "$@" || rc=$?
  fi
  return "$rc"
}

if [ "$MODE" = "repair" ]; then
  deep_repair
  exit $?
fi
if [ "$MODE" = "install-daemon" ]; then
  # Internal: spawned detached (spawn_detached) by the installer viewer.
  # Runs first-install stages in background; survives app close.
  install_daemon_main
  exit $?
fi
if [ "$MODE" = "vault-snapshot-bg" ]; then
  # Internal: detached per-stage checkpoint snapshot (v2.2.7).
  # Lock-guarded inside vault_snapshot; busy means skip.
  vault_snapshot
  exit $?
fi
if [ "$MODE" = "checkpoint-work" ]; then
  # Internal: spawned detached (spawn_detached) by spawn_checkpoint_work.
  project_auto_commit
  project_sync_to_vault
  exit 0
fi
cleanup_legacy_ip_system
auto_repair_fast
if [ "$MODE" = "removed" ]; then
  ui_title "Removed" "v$APP_VERSION"
  ui_warn "${REMOVED_CMD:-That command} was removed in v2.3.0."
  ui_info "OpenCode now launches on a direct connection."
  ui_hint "Commands: opencode-help · opencode-status · opencode-health"
  exit 0
fi

# Read-only / cheap commands dispatch BEFORE any package install,
# Debian check or login probe: they must work offline, with missing
# optional tools, and without touching the network.
case "$MODE" in
  help) help_cmd; exit 0 ;;
  disk) disk_cmd; exit 0 ;;
  verify) verify_cmd; exit $? ;;
  search-history) search_history_cmd "$@"; exit $? ;;
  logs)
    ui_title "Logs" "backend · newest last${1:+ · filter: $1}"
    ui_pretty_log "$STATE/backend.log" 60 "${1:-}"
    ui_hint "Filter: opencode-logs <word> · install log: opencode-logs install"
    exit 0 ;;
  config) config_cmd "$@"; exit $? ;;
  doctor|health) doctor; exit 0 ;;
  clean) clean_cmd; exit $? ;;
  status) status_cmd; exit 0 ;;
  web) web_cmd "$@"; exit $? ;;
  backup) backup_cmd; exit $? ;;
  export) export_cmd; exit $? ;;
  vault) vault_status; exit 0 ;;
  restore) restore_cmd "$@"; exit $? ;;
  import) import_cmd "$@"; exit $? ;;
  snapshot)
    ensure_storage || exit 1
    ui_register_stages "Hidden vault snapshot"
    ui_header
    run_ui 100 "Hidden vault snapshot" vault_snapshot || exit 1
    ui_done_cursor
    project_sync_to_vault
    vault_status
    exit 0 ;;
  version)
    ui_title "Version" "OpenCode Web $APP_VERSION"
    if command -v proot-distro >/dev/null 2>&1 && debian_ok; then
      login_debian version || true
    fi
    exit 0 ;;
esac

# Self-heal probe: only launch modes, only when the marker is missing
# (login version is time-boxed inside login_debian).
if [ ! -f "$STATE/installed" ] && debian_ok && \
   { [ "$MODE" = "auto" ] || [ "$MODE" = "run" ]; } && \
   login_debian version >/dev/null 2>&1; then
  touch "$STATE/installed" 2>/dev/null || true
fi
if [ ! -f "$STATE/installed" ] && { [ "$MODE" = "auto" ] || [ "$MODE" = "run" ]; }; then
  preflight
  if ! first_install_ui; then
    printf '\033[?25h\033[?1049l'
    echo "Setup did not finish. Reopen the app; it resumes automatically."
    sleep 4
    exit 1
  fi
  # ui_leave cleared INT/TERM traps: re-arm terminal restore so a
  # later Ctrl-C never leaves a hidden cursor / alt-screen behind.
  trap 'printf "\033[?25h\033[?1049l"; exit 130' INT TERM
else
  banner
fi
preflight
log "launch mode=$MODE project=$PROJECT"
if ! ensure_termux_packages; then
  echo "ERROR: PRoot-Distro install failed. Keep the app in foreground, check internet, reopen."
  doctor
  exit 1
fi
if ! ensure_debian; then
  echo "ERROR: Debian is missing or broken. Keep the app in foreground,"
  echo "check internet, then run: opencode-repair"
  sleep 5
  exit 1
fi

export OPENCODE_DIRECT_OK=1
case "$MODE" in
  auto|run)
    rm -f "$STATE/direct-ok" 2>/dev/null || true
    # Recovery checkpoint: only when Android actually killed the last
    # session, time-boxed, whole process tree killed on timeout.
    if [ "$MODE" = "auto" ] && [ -f "$STATE/installed" ] && \
       [ -f "$STATE/.prev-killed" ]; then
      rm -f "$STATE/.prev-killed"
      _avail="$(free_kb "$HOME")"
      if ! is_uint "$_avail" || [ "$_avail" -ge 512000 ]; then
        spawn_checkpoint_work quiet
        _ckpt="$CKPT_PID"
        for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
          kill -0 "$_ckpt" 2>/dev/null || break
          sleep 1
        done
        if kill -0 "$_ckpt" 2>/dev/null; then
          kill_tree "$_ckpt"
        fi
        wait "$_ckpt" 2>/dev/null || true
      fi
    fi
    mark_direct_ok
    write_state_json
    login_debian_retry run "$@"
    ;;
  update)  ui_title "Update" "official OpenCode + weekly upgrades"; ui_spinner_run "Updating" login_debian_retry update ;;
  shell)   mark_direct_ok; login_debian_retry shell ;;
  tools)   ui_title "Dev tools" "full pack inside Debian"; ui_spinner_run "Installing dev pack" login_debian_retry tools ;;
esac
status=$?

crash_loop_guard() {
  # inside.sh records OpenCode's real exit code (tmux attach hides it).
  # 3 abnormal exits within 10 minutes -> one lite repair, never a loop.
  local rec="$STATE/last-opencode-exit" code="" at="" now count_file="$STATE/crash-count"
  [ -f "$rec" ] || return 0
  read -r code at < "$rec" 2>/dev/null || return 0
  rm -f "$rec"
  is_uint "$code" || return 0
  [ "$code" -eq 0 ] && { rm -f "$count_file"; return 0; }
  # User interrupts are not crashes.
  if [ "$code" -eq 130 ] || [ "$code" -eq 143 ]; then return 0; fi
  now="$(date +%s)"
  # Stale or future-dated record: not a fresh crash.
  [ "$(age_since "$at")" -gt 600 ] && return 0
  local first=0 count=0
  if [ -f "$count_file" ]; then
    read -r count first < "$count_file" 2>/dev/null || true
  fi
  is_uint "$count" || count=0
  is_epoch "$first" || first="$now"
  if [ "$(age_since "$first")" -gt 600 ]; then count=0; first="$now"; fi
  count=$((count + 1))
  printf '%s %s\n' "$count" "$first" | atomic_write "$count_file" || true
  log "OpenCode exited abnormally (code $code, $count in 10min)."
  if [ "$count" -ge 3 ]; then
    rm -f "$count_file"
    echo "OpenCode crashed repeatedly; running a quick self-repair..."
    auto_repair_fast
    login_debian version >/dev/null 2>&1 || login_debian_retry install-opencode || true
    echo "Repair done. Reopen the app to continue."
  fi
}

if [ "$MODE" = "auto" ]; then
  crash_loop_guard
  # Release the launch lock before slow post-exit work so reopening
  # is never blocked by a commit/tar; project/snapshot locks still
  # serialize the work itself against the next session.
  if [ "$LAUNCH_LOCK_HELD" = "1" ]; then
    _rp="$(cat "$STATE/running.pid" 2>/dev/null || true)"
    [ "$_rp" = "$$" ] && rm -f "$STATE/running.pid"
    lock_release launch
    LAUNCH_LOCK_HELD=0
  fi
  _avail="$(free_kb "$HOME")"
  if ! is_uint "$_avail" || [ "$_avail" -ge 512000 ]; then
    spawn_checkpoint_work visible
    _post="$CKPT_PID"
    for _i in $(seq 1 30); do
      kill -0 "$_post" 2>/dev/null || break
      sleep 1
    done
    if kill -0 "$_post" 2>/dev/null; then
      kill_tree "$_post"
    fi
    wait "$_post" 2>/dev/null || true
  fi
  vault_auto_snapshot_if_due
  echo
  echo "OpenCode exited. Commands: oc | linux | opencode-status | opencode-backup | opencode-export | opencode-clean | opencode-tools | opencode-doctor"
  echo "Closing this window does NOT stop a running session (see notification)."
fi
exit $status
