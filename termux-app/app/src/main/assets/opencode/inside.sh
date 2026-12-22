#!/bin/bash
# Runs inside Debian (PRoot). Installs/updates official OpenCode and
# launches the WEB version (opencode serve) by default; TUI via cli mode. Everything connects directly — no proxy, no Tor,
# no public-IP system.
set -u
umask 077

export OPENCODE_INSIDE=1
# Test/simulation override only; production proot strips host env and
# the guest home is /root (shared-home bind of the Termux home).
INSIDE_TEST_HOME="${OPENCODE_INSIDE_HOME:-}"
export HOME="${INSIDE_TEST_HOME:-/root}"
case "$HOME" in
  ''|/)
    echo "ERROR: HOME is not usable ('$HOME'); not launching."
    exit 1
    ;;
esac
export PATH="$HOME/.opencode/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive
# Direct connection always: strip any proxy vars leaked from the
# host environment so apt, installers and OpenCode never use one.
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY \
      no_proxy NO_PROXY
STATE="$HOME/.opencode-apk"
PROJECT="$HOME/opencodefiles"
BIN="$HOME/.opencode/bin/opencode"

MODE="${1:-run}"; [ $# -gt 0 ] && shift

# --- small helpers (fail-safe: never block OpenCode opening) ---
is_uint() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
fail_pause() {
  # Keep terminal errors visible long enough to read, but never make
  # captured/non-tty probes (host health checks) sleep.
  if [ -t 0 ] && [ -t 1 ]; then sleep 5; fi
}
free_kb() {
  local out blocks bsize
  out="$(stat -f -c '%a %S' "${1:-/root}" 2>/dev/null || true)"
  blocks="${out%% *}"; bsize="${out##* }"
  if is_uint "$blocks" && is_uint "$bsize" && [ "$bsize" -gt 0 ]; then
    echo $((blocks * bsize / 1024))
    return 0
  fi
  df -kP "${1:-/root}" 2>/dev/null | awk 'NR==2{print $4}'
}
atomic_write() {
  # mktemp = O_EXCL creation: a pre-planted symlink at a predictable
  # tmp path can never redirect the write (audit 05 H7).
  local dest="${1:-}" tmp=""
  [ -n "$dest" ] || return 1
  [ -d "$dest" ] && return 1
  tmp="$(mktemp "$dest.tmp.XXXXXX" 2>/dev/null)" || tmp=""
  if [ -z "$tmp" ]; then
    tmp="$dest.tmp.$BASHPID"
    rm -f "$tmp" 2>/dev/null || true
    ( umask 077; : > "$tmp" ) 2>/dev/null || return 1
  fi
  chmod 600 "$tmp" 2>/dev/null || true
  if cat > "$tmp" 2>/dev/null && mv -f "$tmp" "$dest" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}
atomic_echo() { printf '%s\n' "${1:-}" | atomic_write "${2:-}"; }
pid_is() { # pid_is <pid> <exact-token-or-path-suffix>: PID-reuse guard
  is_uint "${1:-}" || return 1
  kill -0 "$1" 2>/dev/null || return 1
  local cmd="" tok
  cmd="$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null || true)"
  [ -z "$cmd" ] && return 1
  # Anchored token match, not substring: an editor/grep mentioning
  # inside.sh in an argument must not count as the lock owner.
  for tok in $cmd; do
    case "$tok" in "${2:-}"|*/"${2:-}") return 0 ;; esac
  done
  return 1
}
lock_acquire() {
  local dir="$STATE/.lock-${1:-}" pid="" now mtime age=0 tries=0
  [ -n "${1:-}" ] || return 1
  while [ "$tries" -lt 4 ]; do
    if mkdir "$dir" 2>/dev/null; then
      # Owner pid must be recorded, else the lock looks stealable
      # while we are alive (disk-full case, audit 03 F-15).
      if printf '%s\n' "$BASHPID" > "$dir/pid" 2>/dev/null; then
        return 0
      fi
      rm -rf "$dir" 2>/dev/null || true
      return 1
    fi
    pid="$(cat "$dir/pid" 2>/dev/null || true)"
    if is_uint "$pid" && { pid_is "$pid" "inside.sh" || pid_is "$pid" "run.sh"; }; then
      return 1
    fi
    now="$(date +%s)"; mtime="$(stat -c %Y "$dir" 2>/dev/null || echo "$now")"
    is_uint "$mtime" || mtime="$now"
    age=$((now - mtime))
    # Empty/garbage pid + young lock: owner may be between mkdir and
    # pid-write; wait briefly instead of failing or stealing. A lock
    # dated far in the future (clock skew) is corrupt: steal it.
    if [ "$age" -ge -60 ] && [ "$age" -le 5 ] && ! is_uint "$pid"; then
      sleep 1; tries=$((tries+1)); continue
    fi
    if mv "$dir" "$dir.stale.$BASHPID" 2>/dev/null; then
      rm -rf "$dir.stale.$BASHPID" 2>/dev/null || true
      tries=$((tries+1)); continue
    fi
    return 1
  done
  return 1
}
lock_release() {
  local dir="$STATE/.lock-${1:-}" pid=""
  pid="$(cat "$dir/pid" 2>/dev/null || true)"
  [ "$pid" = "$BASHPID" ] && rm -rf "$dir" 2>/dev/null
  return 0
}
stamp_age() { # stamp_age <file>: seconds since stamp; future/corrupt
              # stamps count as ancient so throttles/backoffs can
              # never wedge a feature off forever (clock skew).
  local last=0 now
  now="$(date +%s)"
  [ -f "${1:-}" ] && last="$(head -1 "$1" 2>/dev/null || echo 0)"
  is_uint "$last" || last=0
  if [ "$last" -gt "$now" ]; then echo 999999999; else echo $((now - last)); fi
}
config_get() { # config_get <KEY> <default>: whitelist parse of the
               # shared config.env (data, never sourced). Matches the
               # host parser (run.sh parse_config): leading/trailing
               # space + CRLF + BOM accepted, trailing # comment and
               # surrounding quotes stripped, so a hand-edited
               # UPDATE_CHECK=true / "1" / 1 # x means the same
               # thing on both sides.
  local key="$1" def="$2" line k v
  local val="$def"
  if [ -f "$STATE/config.env" ] && [ -r "$STATE/config.env" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="$(printf '%s' "$line" | tr -d '\r')"
      case "$line" in *=*) ;; *) continue ;; esac
      k="${line%%=*}"; v="${line#*=}"
      k="$(printf '%s' "$k" | tr -d '\357\273\277' | \
           sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      # Same order as the host: comment first, then trim, then one
      # leading/trailing quote (host strips "; ' too, same intent).
      v="$(printf '%s' "$v" | \
           sed 's/[[:space:]]*#.*$//;s/^[[:space:]]*//;s/[[:space:]]*$//;s/^"//;s/"$//;s/^'\''//;s/'\''$//')"
      [ "$k" = "$key" ] && val="$v"
    done < "$STATE/config.env"
  fi
  printf '%s' "$val"
}
config_bool() { # config_bool <KEY> <default 0|1>: same boolean
                # spellings as the host load_config, case-insensitive;
                # anything else falls back to the default, which
                # matches the host's asymmetric default-on/default-off
                # handling for garbage values (audit 07 H2).
  local v
  v="$(config_get "$1" "$2" | tr '[:upper:]' '[:lower:]')"
  case "$v" in
    1|true|yes|on) printf '1' ;;
    0|false|no|off) printf '0' ;;
    *) printf '%s' "$2" ;;
  esac
}
UPDATE_CHECK="$(config_bool UPDATE_CHECK 1)"

# Locale/timezone/terminal: proot strips host env, so guest defaults
# are C locale + UTC. That breaks unicode TUI rendering and makes
# timestamps wrong; compensate here (audit 03 env section).
export LANG="${LANG:-C.UTF-8}"
export LC_ALL="${LC_ALL:-C.UTF-8}"
if [ -z "${TZ:-}" ] && [ -f "$STATE/timezone" ]; then
  _tz="$(head -1 "$STATE/timezone" 2>/dev/null | tr -d '\r')"
  case "$_tz" in
    ''|*[!A-Za-z0-9/_+-]*|/*|*..*) ;;
    *) export TZ="$_tz" ;;
  esac
fi
if [ -z "${TERM:-}" ]; then
  export TERM=xterm-256color
elif command -v infocmp >/dev/null 2>&1 && ! infocmp "$TERM" >/dev/null 2>&1; then
  export TERM=xterm-256color
fi
case "${TERM:-}" in
  *256color*) export COLORTERM="${COLORTERM:-truecolor}" ;;
esac

# --- modern terminal UI (same language as run.sh dashboard) ---
# Truecolor white/dim/green/amber/red on a tty; NO_COLOR, TERM=dumb
# or non-tty (installer log capture, host probes) falls back to the
# same layout in plain text so install.log stays readable and the
# host UI can keep parsing @@PROGRESS / keyword lines.
UI_TTY=0
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != "dumb" ]; then
  UI_TTY=1
fi
if [ "$UI_TTY" = "1" ]; then
  UI_RST=$'\033[0m'; UI_B=$'\033[1m'
  UI_ACC=$'\033[38;2;250;250;250m'   # white accent
  UI_DIM=$'\033[38;2;115;115;115m'   # dim grey
  UI_GRN=$'\033[38;2;74;222;128m'
  UI_AMB=$'\033[38;2;251;191;36m'
  UI_RED=$'\033[38;2;248;113;113m'
  UI_CYN=$'\033[38;2;161;161;161m'
else
  UI_RST=""; UI_B=""; UI_ACC=""; UI_DIM=""; UI_GRN=""; UI_AMB=""
  UI_RED=""; UI_CYN=""
fi
ui_width() {
  local w="${COLUMNS:-0}"
  is_uint "$w" && [ "$w" -gt 0 ] || w="$(tput cols 2>/dev/null || echo 48)"
  is_uint "$w" || w=48
  [ "$w" -gt 72 ] && w=72
  [ "$w" -lt 36 ] && w=36
  printf '%s' "$w"
}
ui_header() { # <title> [subtitle]
  printf '\n  %s%s%s\n' "$UI_B" "$1" "$UI_RST"
  [ -n "${2:-}" ] && printf '  %s%s%s\n' "$UI_DIM" "$2" "$UI_RST"
  printf '\n'
}
ui_row() { # <ok|warn|err|info|run> <text>
  local mark color
  case "$1" in
    ok)   mark="✓"; color="$UI_GRN" ;;
    warn) mark="!"; color="$UI_AMB" ;;
    err)  mark="✗"; color="$UI_RED" ;;
    run)  mark="⠋"; color="$UI_ACC" ;;
    *)    mark="·"; color="$UI_DIM" ;;
  esac
  shift
  printf '  %s%s%s  %s\n' "$color" "$mark" "$UI_RST" "$*"
}
ui_kv() { # <key> <value>
  printf '  %s%-14s%s %s\n' "$UI_DIM" "$1" "$UI_RST" "$2"
}
ui_hint() { printf '  %s%s%s\n' "$UI_DIM" "$*" "$UI_RST"; }
ui_error_card() { # <title> <hint>
  printf '\n'
  ui_row err "$1"
  [ -n "${2:-}" ] && ui_hint "$2"
  printf '\n'
}
ui_bar() { # <pct 0-100> -> gradient bar string (no newline)
  local pct="${1:-0}" w filled i out=""
  is_uint "$pct" || pct=0
  [ "$pct" -gt 100 ] && pct=100
  w=$(( $(ui_width) - 22 )); [ "$w" -lt 10 ] && w=10
  filled=$(( w * pct / 100 ))
  out="${UI_ACC}"
  i=0; while [ "$i" -lt "$filled" ]; do out="${out}━"; i=$((i+1)); done
  out="${out}${UI_DIM}"
  while [ "$i" -lt "$w" ]; do out="${out}━"; i=$((i+1)); done
  printf '%s%s %d%%' "$out" "$UI_RST" "$pct"
}
ui_spin_frame() { # <tick>
  local frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  printf '%s' "${frames:$(( ${1:-0} % 10 )):1}"
}
# Live progress line (tty only): spinner + phase + MB + speed + bar.
# Non-tty callers rely on @@PROGRESS lines for the host dashboard.
ui_progress_line() { # <tick> <label> <done_mb> <total_mb> <speed_mb_s>
  [ "$UI_TTY" = "1" ] || return 0
  local tick="$1" label="$2" done_mb="$3" total_mb="$4" speed="$5" pct=0
  if [ "$total_mb" != "0" ] && [ -n "$total_mb" ]; then
    pct="$(awk -v d="$done_mb" -v t="$total_mb" \
      'BEGIN{ p=(t>0)? d*100/t : 0; if(p>100)p=100; printf "%d", p }')"
    printf '\r\033[K  %s%s%s %s\n\r\033[K  %s  ↓ %s / %s MB · %s MB/s' \
      "$UI_ACC" "$(ui_spin_frame "$tick")" "$UI_RST" "$label" \
      "$(ui_bar "$pct")" "$done_mb" "$total_mb" "$speed"
  else
    printf '\r\033[K  %s%s%s %s\n\r\033[K  %s↓ %s MB · %s MB/s%s' \
      "$UI_ACC" "$(ui_spin_frame "$tick")" "$UI_RST" "$label" \
      "$UI_DIM" "$done_mb" "$speed" "$UI_RST"
  fi
}
ui_progress_clear() {
  [ "$UI_TTY" = "1" ] && printf '\r\033[K\033[A\r\033[K'
  return 0
}

# --- DNS repair (audit 03 F-11) ---
RESOLV_CONF="/etc/resolv.conf"
[ -n "$INSIDE_TEST_HOME" ] && RESOLV_CONF="$STATE/resolv.conf.test"
dns_write_fallbacks() { # preserve existing nameservers, append fallbacks
  local existing=""
  if [ -f "$RESOLV_CONF" ]; then
    existing="$(grep -E '^nameserver[[:space:]]+' "$RESOLV_CONF" 2>/dev/null || true)"
  fi
  # A dangling symlink (systemd-resolved style) makes every write
  # fail silently forever; replace the link with a regular file.
  [ -L "$RESOLV_CONF" ] && rm -f "$RESOLV_CONF" 2>/dev/null
  {
    [ -n "$existing" ] && printf '%s\n' "$existing"
    printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\nnameserver 9.9.9.9\n'
    printf 'options timeout:1 attempts:2 rotate\n'
  } > "$RESOLV_CONF" 2>/dev/null || true
}
dns_repair_fast() {
  # Cheap, no network: only fix absent/dangling/no-nameserver state.
  if [ -L "$RESOLV_CONF" ] && [ ! -e "$RESOLV_CONF" ]; then
    dns_write_fallbacks; return 0
  fi
  if ! grep -Eq '^nameserver[[:space:]]+([^[:space:]]+)' "$RESOLV_CONF" 2>/dev/null; then
    dns_write_fallbacks
  fi
}
dns_repair_deep() {
  # Before apt/installs: a present-but-dead nameserver is never
  # repaired by the fast check. Test real resolution, time-boxed
  # hard (2s/host, deduped): filtered resolvers must not add long
  # delays to the tools stage. Probe the persisted apt mirror too,
  # not only deb.debian.org (audit 08).
  dns_repair_fast
  command -v getent >/dev/null 2>&1 || return 0
  local host mirror="" seen=" "
  [ -f "$STATE/apt-mirror" ] && \
    mirror="$(head -1 "$STATE/apt-mirror" 2>/dev/null | tr -d '
')"
  for host in "$mirror" deb.debian.org; do
    [ -n "$host" ] || continue
    case "$seen" in *" $host "*) continue ;; esac
    seen="$seen$host "
    if timeout 2 getent hosts "$host" >/dev/null 2>&1; then
      return 0
    fi
  done
  dns_write_fallbacks
  # One quick retest so a working fallback resolver is preferred
  # immediately; failure here is not fatal (mirror race decides).
  timeout 2 getent hosts deb.debian.org >/dev/null 2>&1 || true
  return 0
}

APT_OPTS=(-o Acquire::Retries=3
          -o Acquire::http::Timeout=20
          -o Acquire::https::Timeout=20
          -o Acquire::Queue-Mode=access
          -o Acquire::http::Pipeline-Depth=5
          -o DPkg::Lock::Timeout=180
          -o Dpkg::Options::="--force-confold")

retry() {
  local n=1
  until "$@"; do
    if [ "$n" -ge 3 ]; then return 1; fi
    n=$((n+1))
    ui_row warn "Retrying ($n/3) in 5s — check your internet connection"
    sleep 5
  done
}


# --- download progress for the installer UI ---
# Structured lines on stdout (captured into install.log by the host):
#   @@PROGRESS <done_mb> <total_mb> <label>
# total_mb=0 means indeterminate (package lists). Plain-language
# size lines are echoed alongside for the log tail.
APT_ARCHIVES_DIR="/var/cache/apt/archives"
APT_LISTS_DIR="/var/lib/apt/lists"
if [ -n "$INSIDE_TEST_HOME" ]; then
  APT_ARCHIVES_DIR="$STATE/apt-archives.test"
  APT_LISTS_DIR="$STATE/apt-lists.test"
fi
APT_LAST_LOG=""
# Stall watchdog (multi-source fix): an apt install whose .deb
# cache stops growing for this long while apt is still in the
# download phase is killed and retried from other mirrors instead
# of hanging the Linux-tools stage. Env override is for sims.
APT_STALLED=0
APT_STALL_SECS="${OPENCODE_APT_STALL_SECS:-60}"
progress_emit() {
  [ "${UI_TTY:-0}" = "1" ] && return 0
  printf '@@PROGRESS %s %s %s\n' "${1:-0}" "${2:-0}" "${3:-Working}"
}
dir_bytes() { # total bytes of regular files in dir + dir/partial
  local d="${1:-}" total=0 f sz
  [ -d "$d" ] || { echo 0; return 0; }
  for f in "$d"/* "$d"/partial/*; do
    [ -f "$f" ] || continue
    sz="$(stat -c %s "$f" 2>/dev/null || echo 0)"
    is_uint "$sz" && total=$((total + sz))
  done
  echo "$total"
}
dir_mb() { echo $(( $(dir_bytes "${1:-}") / 1048576 )); }
mb10_of_bytes() { # bytes -> MB with one decimal (never fake-zero:
                  # whole-MB truncation showed "0 / 80 MB" for the
                  # first megabyte and looked dead on device)
  awk -v b="${1:-0}" 'BEGIN{ printf "%.1f", b/1048576 }'
}
# Lists MB downloaded this session (tenths), carried into the
# install phase so progress never resets to zero between phases.
APT_LISTS_DONE10=0
apt_dry_run_total_mb() { # <fallback_mb> <apt-get args...>: parse
                         # "Need to get X MB" from a dry run
  local fallback="${1:-0}" out line num unit
  shift
  out="$(timeout 60 apt-get "${APT_OPTS[@]}" -o Acquire::Retries=0 \
        "$@" --dry-run 2>/dev/null || true)"
  line="$(printf '%s\n' "$out" | grep -iE 'need to get' | tail -1)"
  if [ -z "$line" ]; then echo "$fallback"; return 0; fi
  num="$(printf '%s' "$line" | \
    sed -nE 's/.*[Nn]eed to get ([0-9]+([.,][0-9]+)?) ?([kKMGT]?B).*/\1/p' | tr ',' '.')"
  unit="$(printf '%s' "$line" | \
    sed -nE 's/.*[Nn]eed to get [0-9]+([.,][0-9]+)? ?([kKMGT]?B).*/\2/p')"
  if [ -z "$num" ]; then echo "$fallback"; return 0; fi
  awk -v n="$num" -v u="$unit" 'BEGIN{
    m=1; if(u=="kB"||u=="KB")m=0.001; else if(u=="MB")m=1;
    else if(u=="GB")m=1024; else if(u=="B")m=0.000001;
    printf "%d", (n*m)+0.5 }'
}
kill_tree_pid() { # <pid>: kill process + descendants via /proc
  local root="${1:-}" d stat rest ppid
  is_uint "$root" || return 0
  for d in /proc/[0-9]*; do
    [ -r "$d/stat" ] || continue
    stat="$(cat "$d/stat" 2>/dev/null)" || continue
    rest="${stat##*) }"
    ppid="$(printf '%s' "$rest" | awk '{print $2}')"
    if [ "$ppid" = "$root" ]; then
      kill_tree_pid "${d#/proc/}"
    fi
  done
  kill -TERM "$root" 2>/dev/null || true
  return 0
}
apt_run_progress() { # <label> <total_mb> <timeout> <cache|lists> <cmd...>
  local label="$1" total_mb="$2" tmo="$3" metric="$4"
  shift 4
  mkdir -p "$STATE" 2>/dev/null || true
  local base_b=0 cur_b=0 done_b=0 flag watcher main_pid="$BASHPID" rc=0
  local carry10=0
  case "$metric" in
    lists) base_b="$(dir_bytes "$APT_LISTS_DIR")" ;;
    *)     base_b="$(dir_bytes "$APT_ARCHIVES_DIR")"
           carry10="${APT_LISTS_DONE10:-0}" ;;
  esac
  flag="$(mktemp "$STATE/.progress-done.XXXXXX" 2>/dev/null)" || flag=""
  [ -n "$flag" ] && rm -f "$flag"
  [ -n "$flag" ] || flag="/tmp/.oc-progress-done.$BASHPID"
  APT_LAST_LOG="$(mktemp "$STATE/.apt-last.XXXXXX" 2>/dev/null)" || APT_LAST_LOG=""
  [ -n "$APT_LAST_LOG" ] || APT_LAST_LOG="/tmp/.oc-apt-last.$BASHPID"
  progress_emit "$(awk -v c="$carry10" 'BEGIN{printf "%.1f", c/10}')" \
    "$total_mb" "$label"
  APT_STALLED=0
  is_uint "$APT_STALL_SECS" || APT_STALL_SECS=60
  : > "$APT_LAST_LOG" 2>/dev/null || true
  timeout "$tmo" "$@" > "$APT_LAST_LOG" 2>&1 &
  local cmd_pid=$!
  # apt output is captured, never streamed raw: the watcher renders
  # spinner + phase + size + speed; errors surface as a card.
  ( tick=0; last_b=-1; stall_ticks=0; prev_b=0; prev_t=$(date +%s)
    while [ ! -e "$flag" ] && kill -0 "$main_pid" 2>/dev/null; do
      # 1s ticks, emit every 3rd: finishing apt must not wait out a
      # full 3s watcher sleep before the stage can complete.
      sleep 1
      [ -e "$flag" ] && break
      tick=$((tick + 1)); [ $((tick % 3)) -ne 0 ] && continue
      case "$metric" in
        lists) cur_b="$(dir_bytes "$APT_LISTS_DIR")" ;;
        *)     cur_b="$(dir_bytes "$APT_ARCHIVES_DIR")" ;;
      esac
      done_b=$((cur_b - base_b)); [ "$done_b" -lt 0 ] && done_b=0
      done_b=$((done_b + carry10 * 1048576 / 10))
      if [ "$total_mb" -gt 0 ] && \
         [ "$done_b" -gt $((total_mb * 1048576)) ]; then
        done_b=$((total_mb * 1048576))
      fi
      # Phase from the captured apt log (never shown raw).
      phase="downloading"
      if [ "$metric" = "lists" ]; then
        phase="updating package lists"
      elif grep -qE 'Unpacking|Setting up|Selecting previously' \
           "$APT_LAST_LOG" 2>/dev/null; then
        phase="installing"
      elif grep -qE '^(Get|Hit|Ign):' "$APT_LAST_LOG" 2>/dev/null; then
        phase="downloading"
      fi
      now_t=$(date +%s); dt=$((now_t - prev_t)); [ "$dt" -lt 1 ] && dt=1
      speed="$(awk -v d=$((done_b - prev_b)) -v t="$dt" \
        'BEGIN{ v=d/1048576/t; if(v<0)v=0; printf "%.1f", v }')"
      prev_b="$done_b"; prev_t="$now_t"
      progress_emit "$(mb10_of_bytes "$done_b")" "$total_mb" \
        "$label · $phase"
      ui_progress_line "$tick" "$label · $phase" \
        "$(mb10_of_bytes "$done_b")" "$total_mb" "$speed"
      # Stall watchdog: cache metric only, download phase only
      # (unpack/configure legitimately leaves the cache unchanged).
      if [ "$metric" = "cache" ] && [ "$APT_STALL_SECS" -gt 0 ] && \
         kill -0 "$cmd_pid" 2>/dev/null; then
        if [ "$cur_b" != "$last_b" ]; then
          last_b="$cur_b"; stall_ticks=0
        else
          stall_ticks=$((stall_ticks + 3))
          if [ "$stall_ticks" -ge "$APT_STALL_SECS" ] && \
             ! grep -qE 'Unpacking|Setting up|Selecting previously|already the newest' \
               "$APT_LAST_LOG" 2>/dev/null; then
            ui_progress_clear
            ui_row warn "Download stalled ${APT_STALL_SECS}s — switching source"
            : > "$flag.stalled" 2>/dev/null || true
            kill_tree_pid "$cmd_pid"
            ( sleep 5; kill -KILL "$cmd_pid" 2>/dev/null || true ) &
            break
          fi
        fi
      fi
    done ) &
  watcher=$!
  wait "$cmd_pid" 2>/dev/null; rc=$?
  : > "$flag" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  ui_progress_clear
  if [ -e "$flag.stalled" ]; then
    APT_STALLED=1
    [ "$rc" = "0" ] && rc=124
  fi
  rm -f "$flag" "$flag.stalled" 2>/dev/null || true
  case "$metric" in
    lists) cur_b="$(dir_bytes "$APT_LISTS_DIR")" ;;
    *)     cur_b="$(dir_bytes "$APT_ARCHIVES_DIR")" ;;
  esac
  done_b=$((cur_b - base_b)); [ "$done_b" -lt 0 ] && done_b=0
  if [ "$metric" = "lists" ] && [ "$rc" = "0" ]; then
    APT_LISTS_DONE10=$((done_b * 10 / 1048576))
  fi
  done_b=$((done_b + carry10 * 1048576 / 10))
  if [ "$total_mb" -gt 0 ] && { [ "$rc" = "0" ] || \
       [ "$done_b" -gt $((total_mb * 1048576)) ]; }; then
    done_b=$((total_mb * 1048576))
  fi
  progress_emit "$(mb10_of_bytes "$done_b")" "$total_mb" "$label"
  return "$rc"
}
apt_transient_failure() {
  [ -n "$APT_LAST_LOG" ] && [ -f "$APT_LAST_LOG" ] && \
    grep -qiE 'could not get lock|unable to acquire|temporary failure|connection timed out|failed to fetch|network is unreachable|hash sum mismatch|connection reset|503|502|429' \
      "$APT_LAST_LOG" 2>/dev/null
}
apt_install_stage() { # <label> <estimate_mb> <packages...>
  local label="$1" estimate="$2" attempt=1 total mirror rc stalled
  shift 2
  while [ "$attempt" -le 3 ]; do
    mirror="$(apt_sources_label)"
    [ -n "$mirror" ] || mirror="Debian mirror"
    total="$(apt_dry_run_total_mb "$estimate" install -y \
      --no-install-recommends "$@")"
    is_uint "$total" || total=0
    if [ "$total" -gt 0 ]; then
      # Done counts lists already downloaded this session, so the
      # total must include them or the bar would clamp early.
      total=$((total + ${APT_LISTS_DONE10:-0} / 10))
      ui_row run "Downloading $label · $total MB via $mirror"
    else
      ui_row run "Downloading $label via $mirror"
    fi
    ui_hint "Linux tools sources: $mirror"
    apt_run_progress "$label" "$total" 600 cache \
      apt-get "${APT_OPTS[@]}" install -y --no-install-recommends "$@"
    rc=$?; stalled="${APT_STALLED:-0}"
    if [ "$rc" = "0" ]; then
      # .deb cache is kept on purpose (never apt-get clean): a
      # resume/reinstall reuses it instead of re-downloading.
      ui_row ok "$label ready · cache saved for resume ($(dir_mb "$APT_ARCHIVES_DIR") MB)"
      return 0
    fi
    # Retry only stall/transient lock/network failures, not real
    # errors (missing package, disk full): those fail fast.
    if [ "$attempt" -lt 3 ] && \
       { [ "$stalled" = "1" ] || apt_transient_failure; }; then
      attempt=$((attempt + 1))
      if [ "$attempt" = "2" ]; then
        # Another source: re-race excluding the current best host
        # and rewrite sources with the next mirror set.
        ui_row warn "Retrying $label from another source ($attempt/3)"
        apt_update_with_fallback force "$(apt_mirror_current)" || \
          ui_hint "Source switch failed; retrying with current sources"
      else
        # Last resort: fetch .debs directly (parallel curl across
        # ranked mirrors) into the apt cache, then install.
        ui_row warn "Retrying $label with direct download ($attempt/3)"
        apt_direct_fetch "$@" || \
          ui_hint "Direct download incomplete; apt will fetch the rest"
      fi
      sleep 2
      continue
    fi
    ui_error_card "$label failed" \
      "Check internet, then reopen — setup resumes from cache."
    grep -aiE 'E:|error|failed|unable|cannot' "$APT_LAST_LOG" 2>/dev/null | \
      tail -5 | sed 's/^/    /' || true
    return "$rc"
  done
  return 1
}

# --- apt mirror fallback (audit 08) ---
# Rootfs apt points at deb.debian.org and runs direct (proxy unset
# for apt by design); from a filtered network that can stall/fail
# the whole first-run tools install. Probe-then-rewrite: a working
# apt is never touched. Only on update failure, rewrite the mirror
# host (suites/components/paths identical, debian-security mapped to
# the same mirror's /debian-security) and retry, in order:
# deb.debian.org -> TUNA -> USTC -> Yandex -> ftp.debian.org.
# The winner persists in sources + $STATE/apt-mirror (marker lives
# in shared home, so a wiped rootfs reapplies it before probing).
# Originals are backed up once as *.opencode-orig and restored if
# every mirror fails. https first where ca-certificates exists
# (apt verifies Release signatures either way), http as fallback.
APT_SOURCES_LIST="/etc/apt/sources.list"
APT_SOURCES_D="/etc/apt/sources.list.d"
if [ -n "$INSIDE_TEST_HOME" ]; then
  APT_SOURCES_LIST="$STATE/apt-sources.list.test"
  APT_SOURCES_D="$STATE/apt-sources.list.d.test"
fi
APT_MIRRORS="deb.debian.org mirrors.tuna.tsinghua.edu.cn mirrors.ustc.edu.cn mirror.yandex.ru ftp.debian.org"
APT_KNOWN_HOSTS='deb\.debian\.org|ftp\.debian\.org|security\.debian\.org|mirrors\.tuna\.tsinghua\.edu\.cn|mirrors\.ustc\.edu\.cn|mirror\.yandex\.ru'

apt_sources_files() {
  [ -f "$APT_SOURCES_LIST" ] && printf '%s\n' "$APT_SOURCES_LIST"
  local f
  for f in "$APT_SOURCES_D"/*.list "$APT_SOURCES_D"/*.sources; do
    [ -f "$f" ] && printf '%s\n' "$f"
  done
  return 0
}
apt_mirror_known() {
  case " $APT_MIRRORS " in *" ${1:-} "*) return 0 ;; *) return 1 ;; esac
}
apt_mirror_current() { # first known mirror host in sources, or empty
  local f host
  while IFS= read -r f; do
    host="$(grep -Eo "https?://($APT_KNOWN_HOSTS)" "$f" 2>/dev/null | \
            head -1 | sed 's#^https\?://##')"
    if [ -n "$host" ]; then printf '%s' "$host"; return 0; fi
  done <<EOF
$(apt_sources_files)
EOF
  return 0
}
apt_backup_orig() { # <file>: pristine backup once; sentinel if absent
  local f="$1"
  [ -f "$f.opencode-orig" ] && return 0
  if [ -f "$f" ]; then
    cp -p "$f" "$f.opencode-orig" 2>/dev/null || true
  else
    printf '#opencode-nonexistent\n' > "$f.opencode-orig" 2>/dev/null || true
  fi
  return 0
}
apt_sources_label() { # "m1 + m2 + m3 (parallel)" from live sources
  local f hosts="" h count=0 label=""
  while IFS= read -r f; do
    hosts="$hosts
$(grep -Eo "https?://($APT_KNOWN_HOSTS)" "$f" 2>/dev/null | \
  sed 's#^https\?://##')"
  done <<EOF
$(apt_sources_files)
EOF
  hosts="$(printf '%s\n' "$hosts" | awk 'NF && !seen[$0]++')"
  for h in $hosts; do
    count=$((count + 1))
    [ -n "$label" ] && label="$label + "
    label="$label$h"
  done
  [ "$count" -gt 1 ] && label="$label (parallel)"
  printf '%s' "$label"
  return 0
}
apt_sources_write_multi() { # <"scheme host">...: top mirrors as
  # parallel sources. apt (Queue-Mode=access) downloads different
  # .debs from different hosts at once; duplicate suites across
  # hosts are fine (same versions, apt picks any). Security suite
  # only from the best mirror. .d entries with known mirrors are
  # disabled (renamed) so they cannot shadow the multi set;
  # apt_sources_restore puts everything back.
  [ "$#" -ge 1 ] || return 1
  mkdir -p "$(dirname "$APT_SOURCES_LIST")" 2>/dev/null || return 1
  apt_backup_orig "$APT_SOURCES_LIST"
  local tmp pair scheme host first=1 f
  tmp="$(mktemp "$APT_SOURCES_LIST.tmp.XXXXXX" 2>/dev/null)" || return 1
  {
    printf '# OpenCode multi-source: parallel Debian mirrors\n'
    for pair in "$@"; do
      scheme="${pair%% *}"; host="${pair##* }"
      printf 'deb %s://%s/debian bookworm main contrib non-free non-free-firmware\n' \
        "$scheme" "$host"
      printf 'deb %s://%s/debian bookworm-updates main contrib non-free non-free-firmware\n' \
        "$scheme" "$host"
      if [ "$first" = "1" ]; then
        printf 'deb %s://%s/debian-security bookworm-security main contrib non-free non-free-firmware\n' \
          "$scheme" "$host"
        first=0
      fi
    done
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$APT_SOURCES_LIST" 2>/dev/null || { rm -f "$tmp"; return 1; }
  rm -f "$tmp" 2>/dev/null || true
  for f in "$APT_SOURCES_D"/*.list "$APT_SOURCES_D"/*.sources; do
    [ -f "$f" ] || continue
    if grep -Eq "https?://($APT_KNOWN_HOSTS)" "$f" 2>/dev/null; then
      apt_backup_orig "$f"
      mv -f "$f" "$f.opencode-disabled" 2>/dev/null || true
    fi
  done
  return 0
}
apt_mirror_rewrite() { # <host> <scheme>: host-swap known mirrors in
                       # sources.list + deb822 .sources alike.
                       # Returns 2 if no known mirror present.
  local host="$1" scheme="$2" f tmp changed=0
  while IFS= read -r f; do
    grep -Eq "https?://($APT_KNOWN_HOSTS)(/debian(-security)?)?([/[:space:]]|$)" \
      "$f" 2>/dev/null || continue
    # Back up the pristine original once; never overwrite it.
    apt_backup_orig "$f"
    tmp="$(mktemp "$f.tmp.XXXXXX" 2>/dev/null)" || return 1
    # Host-swap, then dedupe: collapsing a multi-source file to a
    # single host would otherwise leave duplicate deb lines.
    if sed -E "s#https?://($APT_KNOWN_HOSTS)(/debian(-security)?)?([/[:space:]]|\$)#$scheme://$host\2\4#g" \
         "$f" 2>/dev/null | awk '!seen[$0]++' > "$tmp" 2>/dev/null && \
       cat "$tmp" > "$f" 2>/dev/null; then
      changed=1
    else
      rm -f "$tmp" 2>/dev/null || true
      return 1
    fi
    rm -f "$tmp" 2>/dev/null || true
  done <<EOF
$(apt_sources_files)
EOF
  [ "$changed" = "1" ] || return 2
  return 0
}
apt_sources_create() { # <host> <scheme>: no usable sources at all
  mkdir -p "$(dirname "$APT_SOURCES_LIST")" 2>/dev/null || return 1
  apt_backup_orig "$APT_SOURCES_LIST"
  {
    printf 'deb %s://%s/debian bookworm main contrib non-free non-free-firmware\n' "$2" "$1"
    printf 'deb %s://%s/debian bookworm-updates main contrib non-free non-free-firmware\n' "$2" "$1"
    printf 'deb %s://%s/debian-security bookworm-security main contrib non-free non-free-firmware\n' "$2" "$1"
  } > "$APT_SOURCES_LIST" 2>/dev/null
}
apt_sources_restore() {
  local f orig
  # Re-enable .d files disabled by the multi-source writer first,
  # then pristine .opencode-orig content wins over both.
  for f in "$APT_SOURCES_D"/*.opencode-disabled; do
    [ -f "$f" ] || continue
    mv -f "$f" "${f%.opencode-disabled}" 2>/dev/null || true
  done
  while IFS= read -r f; do
    orig="$f.opencode-orig"
    [ -f "$orig" ] || continue
    if grep -qx '#opencode-nonexistent' "$orig" 2>/dev/null; then
      rm -f "$f" "$orig" 2>/dev/null || true
    else
      cat "$orig" > "$f" 2>/dev/null || true
    fi
  done <<EOF
$APT_SOURCES_LIST
$(apt_sources_files)
EOF
  return 0
}
apt_update_probe() { # <timeout-seconds> [mirror-label]: one
                     # time-boxed update, no internal retries, short
                     # connect timeouts, lists-growth progress with
                     # mirror + phase so the UI never looks dead
  local label="Linux tools: updating package lists"
  [ -n "${2:-}" ] && label="$label via $2"
  ui_row run "Downloading package lists via ${2:-current sources}"
  apt_run_progress "$label" 0 "${1:-90}" lists \
    apt-get "${APT_OPTS[@]}" \
    -o Acquire::Retries=0 \
    -o Acquire::http::Timeout=10 \
    -o Acquire::https::Timeout=10 \
    update
}
apt_mirror_probe_one() { # <scheme> <host> <outfile>: 8s-capped HEAD
                         # of the bookworm InRelease; writes
                         # "<score_ms> <scheme> <host>" on success
  local scheme="$1" host="$2" outfile="$3" rc=1 start end elapsed line
  local url="$scheme://$host/debian/dists/bookworm/InRelease"
  start="$(date +%s%N 2>/dev/null || echo 0)"
  is_uint "$start" || start=$(( $(date +%s) * 1000000000 ))
  if command -v curl >/dev/null 2>&1; then
    timeout 8 curl -q -fsSI --connect-timeout 5 --max-time 8 \
      -o /dev/null "$url" 2>/dev/null; rc=$?
  elif command -v wget >/dev/null 2>&1; then
    timeout 8 wget -q --spider --timeout=5 --tries=1 "$url" \
      2>/dev/null; rc=$?
  elif [ "$scheme" = "http" ]; then
    # Minimal rootfs may have neither curl nor wget yet (they are
    # stage-1 tools): plain HTTP HEAD via bash /dev/tcp.
    ( exec 3<>"/dev/tcp/$host/80" 2>/dev/null || exit 1
      printf 'HEAD /debian/dists/bookworm/InRelease HTTP/1.0\r\nHost: %s\r\n\r\n' \
        "$host" >&3
      IFS= read -r -t 5 line <&3 || exit 1
      case "$line" in *" 200 "*) exit 0 ;; *) exit 1 ;; esac
    ) 2>/dev/null; rc=$?
  fi
  [ "$rc" = "0" ] || return 1
  end="$(date +%s%N 2>/dev/null || echo 0)"
  is_uint "$end" || end=$(( $(date +%s) * 1000000000 ))
  elapsed=$(( (end - start) / 1000000 ))
  [ "$elapsed" -lt 0 ] && elapsed=0
  # Prefer https unless http is clearly faster (apt verifies
  # signatures either way, but https avoids filtered-plain-HTTP).
  [ "$scheme" = "http" ] && elapsed=$((elapsed + 1500))
  printf '%s %s %s\n' "$elapsed" "$scheme" "$host" > "$outfile" 2>/dev/null
  return 0
}
apt_mirror_race() { # <exclude-host>: probe every mirror in parallel
                    # (8s cap), echo ranked "<score> <scheme> <host>"
  local exclude="${1:-}" tmpd mirror scheme schemes pids="" pid
  local hosts_found_list=""
  tmpd="$(mktemp -d "$STATE/.mirror-race.XXXXXX" 2>/dev/null)" || \
    tmpd="$(mktemp -d 2>/dev/null)" || return 1
  schemes="http"
  command -v curl >/dev/null 2>&1 && schemes="https http"
  for mirror in $APT_MIRRORS; do
    [ "$mirror" = "$exclude" ] && continue
    for scheme in $schemes; do
      apt_mirror_probe_one "$scheme" "$mirror" \
        "$tmpd/$mirror.$scheme" &
      pids="$pids $!"
    done
  done
  # Poll result files until 3 distinct hosts answered (multi-
  # source set), or 4s passed with at least one answer, then kill
  # the stragglers instead of waiting out every hanging mirror
  # (8s probe cap is the backstop).
  local waited=0 hosts_found=0 f base
  while [ "$waited" -lt 45 ]; do
    hosts_found=0
    for f in "$tmpd"/*; do
      [ -s "$f" ] || continue
      base="${f##*/}"; base="${base%.https}"; base="${base%.http}"
      case " $hosts_found_list " in *" $base "*) ;; *)
        hosts_found_list="$hosts_found_list $base" ;; esac
    done
    hosts_found=0
    for base in $hosts_found_list; do hosts_found=$((hosts_found + 1)); done
    [ "$hosts_found" -ge 3 ] && [ "$waited" -ge 2 ] && break
    [ "$hosts_found" -ge 1 ] && [ "$waited" -ge 20 ] && break
    sleep 0.2 2>/dev/null || sleep 1
    waited=$((waited + 1))
  done
  for pid in $pids; do kill "$pid" 2>/dev/null || true; done
  for pid in $pids; do wait "$pid" 2>/dev/null || true; done
  cat "$tmpd"/* 2>/dev/null | sort -n
  rm -rf "$tmpd" 2>/dev/null || true
  return 0
}
apt_update_with_fallback() { # [force] [exclude-host]
  mkdir -p "$STATE" 2>/dev/null || true
  local force="${1:-}" exclude="${2:-}"
  local marker="" current="" mirror scheme schemes rc ranked
  local score tried=0 tmo nhosts=0 best="" label
  local -a pair_list=()
  [ -f "$STATE/apt-mirror" ] && \
    marker="$(head -1 "$STATE/apt-mirror" 2>/dev/null | tr -d '\r')"
  apt_mirror_known "$marker" || marker=""
  current="$(apt_mirror_current)"
  if [ -n "$marker" ] && [ "$current" != "$marker" ]; then
    # Rootfs was wiped/replaced but shared-home marker survived:
    # reapply the known-good mirror before probing.
    scheme=http
    [ -f /etc/ssl/certs/ca-certificates.crt ] && scheme=https
    apt_mirror_rewrite "$marker" "$scheme" || \
      apt_sources_create "$marker" "$scheme" || true
    current="$marker"
  fi
  # Never break a working apt, but never slog either: one quick
  # probe of the current sources, change nothing on success. No
  # persisted mirror yet = first run on a possibly filtered
  # network: 15s is enough to tell, then race. A known-good
  # persisted mirror gets 45s (slow-but-working must not churn).
  local probe_tmo=45
  [ -z "$marker" ] && probe_tmo=15
  if [ "$force" != "force" ]; then
    ui_row run "Checking Debian package lists via ${current:-current sources}"
    if apt_update_probe "$probe_tmo" "${current:-current sources}"; then
      [ -n "$current" ] && atomic_echo "$current" "$STATE/apt-mirror" || true
      ui_row ok "apt mirror OK: ${current:-current sources}"
      return 0
    fi
    ui_row warn "apt update failed via ${current:-current sources} — racing Debian mirrors"
  else
    ui_row run "Switching Debian sources — racing mirrors"
  fi
  ranked="$(apt_mirror_race "${exclude:-$current}")"
  # One entry per host (best scheme/score wins), fastest first.
  ranked="$(printf '%s\n' "$ranked" | awk 'NF && !seen[$3]++')"
  [ -n "$ranked" ] && \
    printf '%s\n' "$ranked" | atomic_write "$STATE/apt-mirrors-ranked" || true
  if [ -z "$ranked" ]; then
    ui_error_card "No Debian mirror reachable" "Original sources restored. Check internet and reopen — setup resumes."
    apt_sources_restore
    return 1
  fi
  printf '%s\n' "$ranked" | head -5 | \
    while read -r score scheme mirror; do
      ui_hint "mirror candidate: $scheme://$mirror (${score}ms)"
    done
  # Multi-source first: top 3 reachable mirrors in parallel.
  while read -r score scheme mirror; do
    [ -n "$mirror" ] || continue
    nhosts=$((nhosts + 1))
    [ "$nhosts" -gt 3 ] && break
    [ -z "$best" ] && best="$mirror"
    pair_list+=("$scheme $mirror")
  done <<EOF
$ranked
EOF
  if [ "$nhosts" -ge 2 ]; then
    if apt_sources_write_multi "${pair_list[@]}"; then
      label="$(apt_sources_label)"
      ui_hint "Linux tools sources: $label"
      if apt_update_probe 120 "$label"; then
        atomic_echo "$best" "$STATE/apt-mirror" || true
        ui_row ok "apt mirror OK: $label (saved for future runs)"
        return 0
      fi
      ui_hint "Multi-source update failed; trying single mirrors"
    fi
  fi
  # Fastest first; at most 3 candidates get a real apt update so a
  # filtered network fails in bounded time, not ~17 minutes.
  while read -r score scheme mirror; do
    [ -n "$mirror" ] || continue
    tried=$((tried + 1))
    [ "$tried" -gt 3 ] && break
    apt_mirror_rewrite "$mirror" "$scheme"; rc=$?
    if [ "$rc" = "2" ]; then
      apt_sources_create "$mirror" "$scheme" || continue
    elif [ "$rc" != "0" ]; then
      continue
    fi
    tmo=60; [ "$tried" = "1" ] && tmo=120
    ui_row run "Trying apt mirror $scheme://$mirror"
    if apt_update_probe "$tmo" "$mirror"; then
      atomic_echo "$mirror" "$STATE/apt-mirror" || true
      ui_row ok "apt mirror OK: $mirror (saved for future runs)"
      return 0
    fi
    ui_hint "mirror failed: $scheme://$mirror"
  done <<EOF
$ranked
EOF
  ui_error_card "apt update failed on every mirror" "Original sources restored. Check internet and reopen — setup resumes."
  apt_sources_restore
  return 1
}

apt_direct_fetch() { # <packages...>: last-resort .deb download
  # apt itself failed/stalled twice: fetch the exact .debs apt
  # wants (print-uris) straight into the archives cache, parallel
  # curl from the best mirror first, then per-file fallback across
  # ranked mirrors (same pool path on every mirror). Size-verified;
  # apt then installs from cache. Failure path only.
  local uris line uri file size dest part host url ok=1 fetched=0
  local mirrors="" score scheme mirror
  if [ -f "$STATE/apt-mirrors-ranked" ]; then
    while read -r score scheme mirror; do
      [ -n "$mirror" ] && mirrors="$mirrors $mirror"
    done < "$STATE/apt-mirrors-ranked"
  fi
  [ -n "$mirrors" ] || mirrors=" $(apt_mirror_current) $APT_MIRRORS"
  uris="$(timeout 60 apt-get "${APT_OPTS[@]}" install -y \
    --no-install-recommends --print-uris "$@" 2>/dev/null | \
    grep -E "^'https?://")"
  if [ -z "$uris" ]; then
    ui_hint "Direct download: nothing to fetch (already cached)"
    return 0
  fi
  mkdir -p "$APT_ARCHIVES_DIR/partial" 2>/dev/null || return 1
  ui_row run "Downloading packages directly from ranked mirrors"
  # Pass 1: parallel curl of every missing .deb from the best
  # mirror (host-swapped URIs); pass 2 verifies + falls back.
  if command -v curl >/dev/null 2>&1; then
    local -a curl_args=(-q -fsSL --parallel --parallel-max 5
      --connect-timeout 10 --max-time 300)
    local best_host="${mirrors# }"; best_host="${best_host%% *}"
    local any=0
    while IFS= read -r line; do
      uri="$(printf '%s' "$line" | sed -nE "s/^'([^']+)'.*/\1/p")"
      file="$(printf '%s' "$line" | awk '{print $2}')"
      size="$(printf '%s' "$line" | awk '{print $3}')"
      file="${file##*/}"
      [ -n "$uri" ] && [ -n "$file" ] || continue
      dest="$APT_ARCHIVES_DIR/$file"
      if [ -f "$dest" ] && is_uint "$size" && \
         [ "$(stat -c %s "$dest" 2>/dev/null || echo 0)" = "$size" ]; then
        continue
      fi
      url="$(printf '%s' "$uri" | \
        sed -E "s#^https?://[^/]+#https://$best_host#")"
      curl_args+=(-o "$APT_ARCHIVES_DIR/partial/$file" "$url")
      any=1
    done <<EOF
$uris
EOF
    [ "$any" = "1" ] && timeout 330 curl "${curl_args[@]}" 2>/dev/null || true
  fi
  # Pass 2: verify sizes, per-file fallback across mirrors.
  while IFS= read -r line; do
    uri="$(printf '%s' "$line" | sed -nE "s/^'([^']+)'.*/\1/p")"
    file="$(printf '%s' "$line" | awk '{print $2}')"
    size="$(printf '%s' "$line" | awk '{print $3}')"
    file="${file##*/}"
    [ -n "$uri" ] && [ -n "$file" ] || continue
    dest="$APT_ARCHIVES_DIR/$file"
    part="$APT_ARCHIVES_DIR/partial/$file"
    if [ -f "$dest" ] && is_uint "$size" && \
       [ "$(stat -c %s "$dest" 2>/dev/null || echo 0)" = "$size" ]; then
      fetched=$((fetched + 1)); continue
    fi
    if [ -f "$part" ] && is_uint "$size" && \
       [ "$(stat -c %s "$part" 2>/dev/null || echo 0)" = "$size" ]; then
      mv -f "$part" "$dest" 2>/dev/null && fetched=$((fetched + 1))
      continue
    fi
    rm -f "$part" 2>/dev/null || true
    local got=0
    for host in $mirrors; do
      url="$(printf '%s' "$uri" | \
        sed -E "s#^https?://[^/]+#https://$host#")"
      if command -v curl >/dev/null 2>&1; then
        timeout 300 curl -q -fsSL --connect-timeout 10 --max-time 300 \
          -o "$part" "$url" 2>/dev/null || { rm -f "$part"; continue; }
      elif command -v wget >/dev/null 2>&1; then
        timeout 300 wget -q --timeout=15 --tries=1 -O "$part" "$url" \
          2>/dev/null || { rm -f "$part"; continue; }
      else
        break
      fi
      if is_uint "$size" && \
         [ "$(stat -c %s "$part" 2>/dev/null || echo 0)" != "$size" ]; then
        rm -f "$part" 2>/dev/null || true
        continue
      fi
      mv -f "$part" "$dest" 2>/dev/null && got=1
      break
    done
    if [ "$got" = "1" ]; then
      fetched=$((fetched + 1))
    else
      ui_row warn "Direct download failed for $file from every mirror"
      ok=0
    fi
    progress_emit "$(mb10_of_bytes "$(dir_bytes "$APT_ARCHIVES_DIR")")" 0 \
      "Linux tools: direct .deb download"
  done <<EOF
$uris
EOF
  ui_row ok "Downloaded $fetched package(s) · cache $(dir_mb "$APT_ARCHIVES_DIR") MB"
  [ "$ok" = "1" ]
}
repair_dpkg() {
  # Never delete dpkg/apt locks; flock dies with the killed process.
  # Only called on install paths, never on probes (audit 03 F-09).
  if [ -n "$(dpkg --audit 2>/dev/null)" ]; then
    ui_row run "Repairing interrupted Debian package install"
    timeout 300 dpkg --configure -a || true
    timeout 300 apt-get "${APT_OPTS[@]}" install -f -y || true
  fi
}

core_tools_ok() {
  # Only what OpenCode itself needs to open. python3/node are NOT
  # core (v2.2.7): they are the background pack below.
  local c
  for c in curl git tmux tar rg unzip; do
    command -v "$c" >/dev/null 2>&1 || return 1
  done
  [ -f /etc/ssl/certs/ca-certificates.crt ] || [ -n "$INSIDE_TEST_HOME" ]
}
pack_tools_ok() { # python+node pack (background, never blocking)
  local c
  for c in python3 node npm jq nano vim ssh zip rsync tree sqlite3 htop; do
    command -v "$c" >/dev/null 2>&1 || return 1
  done
}
topup_tools_ok() {
  local c
  for c in zip rsync tree sqlite3 htop; do
    command -v "$c" >/dev/null 2>&1 || return 1
  done
}
write_profile_d() {
  [ -n "$INSIDE_TEST_HOME" ] && return 0
  if [ ! -f /etc/profile.d/opencode.sh ]; then
    mkdir -p /etc/profile.d 2>/dev/null || true
    printf 'export PATH="$HOME/.opencode/bin:$PATH"\n' \
      > /etc/profile.d/opencode.sh 2>/dev/null || true
  fi
}

ensure_tools() {
  # Markers live in shared home, tools live in the rootfs: a wiped /
  # replaced rootfs keeps markers but loses tools. Verify the real
  # commands every launch and self-heal the markers (audit 03 F-03).
  if [ -f "$STATE/tools-installed" ] && ! core_tools_ok; then
    ui_row warn "Debian tools missing — reinstalling"
    rm -f "$STATE/tools-installed" "$STATE/tools-v2-installed" \
          "$STATE/tools-v3-installed" "$STATE/tools-v4-installed"
  fi
  if [ -f "$STATE/tools-v3-installed" ] && ! topup_tools_ok; then
    rm -f "$STATE/tools-v2-installed" "$STATE/tools-v3-installed"
  fi
  if [ -f "$STATE/tools-v4-installed" ] && ! pack_tools_ok; then
    rm -f "$STATE/tools-v4-installed"
  fi
  write_profile_d
  if [ ! -f "$STATE/tools-installed" ]; then
    # First-run install is serialized: a double launch must not race
    # two apt/dpkg runs (audit 03 F-09). Wait for the other session,
    # then re-check; take over if it died.
    # Wall-clock deadline, not an iteration count: each pass can
    # itself take seconds (lock probes, core_tools_ok), so counting
    # passes silently multiplies the real wait (audit 07 M6).
    local deadline=$(( $(date +%s) + 300 )) announced=0
    while ! lock_acquire tools-install; do
      if [ -f "$STATE/tools-installed" ] && core_tools_ok; then
        break
      fi
      if [ "$(date +%s)" -ge "$deadline" ]; then
        ui_error_card "Linux tools still installing in another session" "Reopen in a minute."
        return 1
      fi
      if [ "$announced" = "0" ]; then
        announced=1
        ui_row run "Linux tools setup running in another session — waiting"
      fi
      sleep 2
    done
    if [ ! -f "$STATE/tools-installed" ] || ! core_tools_ok; then
      dns_repair_deep
      repair_dpkg
      ui_header "Linux tools" "Core only — what OpenCode needs. Python+Node install later in background."
      if ! apt_update_with_fallback; then
        lock_release tools-install; return 1
      fi
      ui_row run "Installing core tools"
      # Estimate 0 = unknown: if the dry-run size parse fails the UI
      # shows indeterminate, never a fake total (device: "0 / 80 MB").
      if ! apt_install_stage "Linux tools (core)" 0 \
          curl ca-certificates git ripgrep tmux tar gzip unzip xz-utils; then
        lock_release tools-install; return 1
      fi
      if ! core_tools_ok; then
        ui_error_card "Linux tools finished but core commands are missing" "Reopen the app — setup resumes and repairs."
        lock_release tools-install; return 1
      fi
      ui_row ok "Core tools ready"
      ui_hint "Python+Node install in background. opencode-tools adds the full dev pack."
      write_profile_d
      atomic_echo "$(date +%s)" "$STATE/last-apt-upgrade" || true
      touch "$STATE/tools-installed" "$STATE/tools-v2-installed"
      # Existing full installs already have the pack; mark it so
      # the background top-up does not reinstall anything.
      if pack_tools_ok; then
        touch "$STATE/tools-v3-installed" "$STATE/tools-v4-installed"
      fi
    fi
    lock_release tools-install
  fi
  # Python+Node pack: background only, never blocks launch or the
  # installer. Spawned on normal launches (not during installer
  # stages, so it cannot race the vault snapshot); 1h failure
  # backoff; apt-topup lock serializes against other apt work.
  if [ ! -f "$STATE/tools-v4-installed" ]; then
    if pack_tools_ok; then
      touch "$STATE/tools-v2-installed" "$STATE/tools-v3-installed" \
            "$STATE/tools-v4-installed"
    elif [ "$MODE" != "run" ] && [ "$MODE" != "shell" ]; then
      : # installer running; pack starts on first normal launch
    else
      local avail
      avail="$(free_kb /root)"
      if is_uint "$avail" && [ "$avail" -lt 614400 ]; then
        ui_row warn "Low disk space — skipping Python+Node pack (opencode-clean)"
      elif [ "$(stamp_age "$STATE/tools-pack-attempt")" -lt 3600 ]; then
        : # backed off after a recent attempt; retry in an hour
      else
        atomic_echo "$(date +%s)" "$STATE/tools-pack-attempt" || true
        ui_hint "Python+Node pack installing in background; OpenCode opens now"
        ( trap '' HUP
          if lock_acquire apt-topup; then
            {
              ui_header "Python+Node pack" "Background install — never blocks OpenCode"
              dns_repair_deep
              repair_dpkg
              if apt_update_with_fallback && \
                 apt_install_stage "Python+Node pack (background)" 0 \
                   procps psmisc iproute2 iputils-ping dnsutils jq nano vim \
                   less file openssh-client python3 nodejs npm zip rsync \
                   tree sqlite3 htop && pack_tools_ok; then
                touch "$STATE/tools-v2-installed" \
                      "$STATE/tools-v3-installed" \
                      "$STATE/tools-v4-installed"
                rm -f "$STATE/tools-pack-attempt"
                ui_row ok "Python+Node pack ready"
              else
                ui_row warn "Python+Node pack failed — retry in an hour"
              fi
            } >> "$STATE/tools-pack.log" 2>&1
            lock_release apt-topup
          fi
        ) >/dev/null 2>&1 &
      fi
    fi
  fi
  core_tools_ok
}

ensure_dev_tools() {
  if [ -f "$STATE/dev-tools-installed" ] && \
     command -v gcc >/dev/null 2>&1 && command -v pip3 >/dev/null 2>&1; then
    ui_row ok "Dev pack already installed"
    return 0
  fi
  rm -f "$STATE/dev-tools-installed"
  dns_repair_deep
  repair_dpkg
  ui_header "Dev pack" "build-essential · pip · headers"
  apt_update_with_fallback || return 1
  apt_install_stage "Dev pack" 0 \
    build-essential python3-pip python3-venv pkg-config || return 1
  if command -v gcc >/dev/null 2>&1 && command -v pip3 >/dev/null 2>&1; then
    touch "$STATE/dev-tools-installed"
  fi
  ui_row ok "Dev pack installed"
}

jsonc_ok() {
  # String-aware JSONC validation (audit 03 F-06): strip // and /* */
  # comments and trailing commas ONLY outside strings. The old regex
  # version judged valid inline comments corrupt and reverted the
  # user's config on every launch.
  python3 - "$1" <<'PY' >/dev/null 2>&1
import json, sys
try:
    text = open(sys.argv[1], encoding="utf-8-sig").read()
except Exception:
    sys.exit(1)
out = []
i, n = 0, len(text)
in_str = False
while i < n:
    c = text[i]
    if in_str:
        out.append(c)
        if c == "\\" and i + 1 < n:
            out.append(text[i + 1]); i += 2; continue
        if c == '"':
            in_str = False
        i += 1; continue
    if c == '"':
        in_str = True; out.append(c); i += 1; continue
    if c == "/" and i + 1 < n and text[i + 1] == "/":
        while i < n and text[i] != "\n":
            i += 1
        continue
    if c == "/" and i + 1 < n and text[i + 1] == "*":
        j = text.find("*/", i + 2)
        if j < 0:
            sys.exit(1)
        # keep newlines so line structure survives
        out.append("\n" * text[i:j].count("\n"))
        i = j + 2; continue
    out.append(c); i += 1
if in_str:
    sys.exit(1)
text = "".join(out)
# trailing commas, outside strings only
out = []
i, n = 0, len(text)
in_str = False
while i < n:
    c = text[i]
    if in_str:
        out.append(c)
        if c == "\\" and i + 1 < n:
            out.append(text[i + 1]); i += 2; continue
        if c == '"':
            in_str = False
        i += 1; continue
    if c == '"':
        in_str = True; out.append(c); i += 1; continue
    if c == ",":
        j = i + 1
        while j < n and text[j] in " \t\r\n":
            j += 1
        if j < n and text[j] in "}]":
            i += 1; continue
    out.append(c); i += 1
try:
    json.loads("".join(out))
except Exception:
    sys.exit(1)
PY
}

protect_json_config() { # <file> <backup> [default-json]
  # Backups/quarantines can hold secrets (auth.json.bak is a live
  # token; opencode.json may carry provider keys): everything this
  # creates is 0600. umask 077 at the top already gives that for
  # new files and atomic_write chmods 600, but cp/mv preserve the
  # source mode, so chmod explicitly too (audit 07 H1, inside side;
  # the host keeps these out of the shared-storage vault).
  local file="$1" backup="$2" def="${3:-}" quarantine=""
  if [ -d "$file" ]; then
    # A directory where the config belongs crashes OpenCode with no
    # repair path; move it aside and restore below.
    quarantine="$file.bad-$(date +%s)-$BASHPID"
    mv "$file" "$quarantine" 2>/dev/null || return 0
    chmod 700 "$quarantine" 2>/dev/null || true
    # Actually restore a valid copy now: without this the path is
    # simply missing until OpenCode recreates it (or fails to).
    if [ -f "$backup" ] && jsonc_ok "$backup"; then
      atomic_write "$file" < "$backup" || true
      chmod 600 "$backup" 2>/dev/null || true
    elif [ -n "$def" ]; then
      printf '%s\n' "$def" | atomic_write "$file" || true
    else
      printf '{}\n' | atomic_write "$file" || true
    fi
    ui_row warn "Config path was a directory — restored a valid copy"
  fi
  [ -f "$file" ] || return 0
  if jsonc_ok "$file"; then
    cmp -s "$file" "$backup" 2>/dev/null || atomic_write "$backup" < "$file" || true
    # A pre-existing backup with loose mode is not rewritten when
    # identical; tighten it anyway.
    [ -f "$backup" ] && chmod 600 "$backup" 2>/dev/null || true
  else
    quarantine="$file.bad-$(date +%s)-$BASHPID"
    if cp "$file" "$quarantine" 2>/dev/null; then
      chmod 600 "$quarantine" 2>/dev/null || true
    fi
    # Keep only the newest 3 quarantined copies (space-safe).
    local listing
    listing="$(for f in "$file".bad-*; do
                 [ -e "$f" ] || continue
                 printf '%s %s\n' "$(stat -c %Y "$f" 2>/dev/null || echo 0)" "$f"
               done | sort -rn | tail -n +4 | cut -d' ' -f2-)"
    if [ -n "$listing" ]; then
      printf '%s\n' "$listing" | while IFS= read -r old; do
        [ -n "$old" ] && rm -f "$old"
      done
    fi
    if [ -f "$backup" ] && jsonc_ok "$backup"; then
      atomic_write "$file" < "$backup" || true
      chmod 600 "$backup" 2>/dev/null || true
    elif [ -n "$def" ]; then
      printf '%s\n' "$def" | atomic_write "$file" || true
    else
      printf '{}\n' | atomic_write "$file" || true
    fi
    ui_row warn "Config file was corrupt — restored a valid copy"
  fi
}

# Touch/mouse for the OpenCode TUI: tmux must forward mouse events
# (tap = click in the input box, swipe = scroll) to the pane, and
# OpenCode's tui.json mouse capture must be on (documented key,
# default true; written explicitly so nothing can turn it off by
# accident). Runs on every launch via init_project, so existing
# installs pick it up on upgrade. User content outside the managed
# tmux block is preserved; an existing tui.json is never rewritten.
ensure_touch_config() {
  local conf="$HOME/.tmux.conf" block tmp
  block='# >>> opencode-cli managed (touch/mouse) >>>
set -g mouse on
set -g history-limit 100000
set -g status-interval 15
set -g status-style "bg=#000000,fg=#fafafa"
set -g status-left "#[fg=#000000,bg=#fafafa,bold] opencodefiles #[fg=#fafafa,bg=#000000] "
set -g status-left-length 24
set -g status-right "#[fg=#737373]%H:%M "
set -g status-right-length 12
set -g window-status-current-style "fg=#ededed,bold"
set -g window-status-style "fg=#737373"
set -g pane-border-style "fg=#262626"
set -g pane-active-border-style "fg=#fafafa"
# <<< opencode-cli managed (touch/mouse) <<<'
  tmp="$(mktemp "$STATE/tmux-conf.XXXXXX" 2>/dev/null)" || tmp=""
  if [ -n "$tmp" ]; then
    if [ -f "$conf" ] && [ ! -L "$conf" ]; then
      # Strip any previous managed block, keep everything else.
      awk '/^# >>> opencode-cli managed/{skip=1} !skip{print} /^# <<< opencode-cli managed/{skip=0}' \
        "$conf" > "$tmp" 2>/dev/null || : > "$tmp"
      # Drop trailing blank lines left by the old block.
      awk 'NF{last=NR} {lines[NR]=$0} END{for(i=1;i<=last;i++) print lines[i]}' \
        "$tmp" > "$tmp.2" 2>/dev/null && mv "$tmp.2" "$tmp"
    else
      : > "$tmp"
    fi
    [ -s "$tmp" ] && printf '\n' >> "$tmp"
    printf '%s\n' "$block" >> "$tmp"
    if [ ! -f "$conf" ] || ! cmp -s "$tmp" "$conf" 2>/dev/null; then
      atomic_write "$conf" < "$tmp" || true
    fi
    rm -f "$tmp" "$tmp.2" 2>/dev/null || true
  fi
  local cfg_dir="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
  if [ ! -f "$cfg_dir/tui.json" ] && [ ! -f "$cfg_dir/tui.jsonc" ]; then
    mkdir -p "$cfg_dir" 2>/dev/null || true
    printf '{\n  "$schema": "https://opencode.ai/tui.json",\n  "mouse": true\n}\n' | \
      atomic_write "$cfg_dir/tui.json" || true
  fi
  return 0
}

# Modern Debian shell: white prompt with git branch + aliases.
# Managed block in ~/.bashrc; user content outside it is preserved.
ensure_shell_config() {
  local rc="$HOME/.bashrc" block tmp
  block='# >>> opencode-cli managed (shell) >>>
__oc_git_branch() {
  local b
  b="$(git symbolic-ref --short HEAD 2>/dev/null)" || return 0
  [ -n "$b" ] && printf " \033[38;2;161;161;161m(%s)\033[0m" "$b"
}
PS1="\[\033[38;2;250;250;250m\]❯\[\033[0m\] \[\033[1m\]\w\[\033[0m\]\$(__oc_git_branch) "
alias oc="/bin/bash ~/.opencode-apk/inside.sh run"
alias opencode="/bin/bash ~/.opencode-apk/inside.sh run"
alias opencode-cli="/bin/bash ~/.opencode-apk/inside.sh cli"
alias proj="cd ~/opencodefiles"
alias ll="ls -lah --color=auto"
alias gs="git status -sb"
alias ..="cd .."
# <<< opencode-cli managed (shell) <<<'
  tmp="$(mktemp "$STATE/bashrc.XXXXXX" 2>/dev/null)" || return 0
  if [ -f "$rc" ] && [ ! -L "$rc" ]; then
    awk '/^# >>> opencode-cli managed \(shell\)/{skip=1} !skip{print} /^# <<< opencode-cli managed \(shell\)/{skip=0}' \
      "$rc" > "$tmp" 2>/dev/null || : > "$tmp"
    awk 'NF{last=NR} {lines[NR]=$0} END{for(i=1;i<=last;i++) print lines[i]}' \
      "$tmp" > "$tmp.2" 2>/dev/null && mv "$tmp.2" "$tmp"
  else
    : > "$tmp"
  fi
  [ -s "$tmp" ] && printf '\n' >> "$tmp"
  printf '%s\n' "$block" >> "$tmp"
  if [ ! -f "$rc" ] || ! cmp -s "$tmp" "$rc" 2>/dev/null; then
    atomic_write "$rc" < "$tmp" || true
  fi
  rm -f "$tmp" "$tmp.2" 2>/dev/null || true
  # Login shells (shell mode execs bash -l) read ~/.profile, which
  # on a minimal rootfs may not source ~/.bashrc: guarantee it.
  if ! grep -q 'bashrc' "$HOME/.profile" 2>/dev/null; then
    printf '\n[ -f ~/.bashrc ] && . ~/.bashrc\n' >> "$HOME/.profile" 2>/dev/null || true
  fi
  return 0
}
shell_help_card() {
  ui_header "Debian shell" "~/opencodefiles · touch: tap = click + keyboard"
  ui_kv "oc" "OpenCode Web (default)"
  ui_kv "oc cli" "OpenCode terminal TUI"
  ui_kv "proj" "go to ~/opencodefiles"
  ui_kv "ll / gs" "list files / git status"
  ui_kv "exit" "leave the shell"
  printf '\n'
}

init_project() {
  ensure_touch_config || true
  ensure_shell_config || true
  mkdir -p "$PROJECT" 2>/dev/null || return 1
  cd "$PROJECT" || return 1
  # Starter files are created once, not resurrected after the user
  # deletes them on purpose.
  if [ ! -f "$STATE/project-initialized" ]; then
    if [ ! -f "$PROJECT/README.md" ]; then
      cat > "$PROJECT/README.md" <<'MD'
# opencodefiles

Your permanent OpenCode project. The app always opens OpenCode here,
in the internal tmux session `opencodefiles`, so your work and session
survive closing the app.
MD
    fi
    if [ ! -f "$PROJECT/AGENTS.md" ]; then
      cat > "$PROJECT/AGENTS.md" <<'MD'
# Project instructions

- This is the user's permanent project directory (~/opencodefiles).
- Keep all created files inside this directory unless asked otherwise.
- Prefer small, verified changes; run tests/builds when available.
MD
    fi
    if [ ! -f "$PROJECT/opencode.json" ] && [ ! -f "$PROJECT/opencode.jsonc" ]; then
      printf '{\n  "$schema": "https://opencode.ai/config.json"\n}\n' | \
        atomic_write "$PROJECT/opencode.json" || true
    fi
    touch "$STATE/project-initialized" 2>/dev/null || true
  fi
  # .gitignore: never append through a planted symlink, never merge
  # with a missing trailing newline, never churn mtime when complete.
  local gi="$PROJECT/.gitignore" pat
  [ -L "$gi" ] && rm -f "$gi" 2>/dev/null
  [ -f "$gi" ] || touch "$gi" 2>/dev/null || true
  if [ -f "$gi" ]; then
    if [ -s "$gi" ] && [ -n "$(tail -c 1 "$gi" 2>/dev/null)" ]; then
      printf '\n' >> "$gi" 2>/dev/null || true
    fi
    for pat in 'node_modules/' '__pycache__/' '.env' '*.env' '.env.*' \
               '!.env.example' '.envrc' '.npmrc' '.netrc' '.pypirc' \
               '.git-credentials' '.aws/' '.ssh/' '.gnupg/' '.kube/' \
               '.docker/' '*.pem' '*.key' '*.p12' '*.pfx' '*.jks' \
               '*.keytab' 'id_rsa*' 'id_ed25519*' 'id_ecdsa*' '*.ppk' \
               'credentials*' '*secret*' '*service-account*.json' \
               'firebase-adminsdk*.json' 'token.json' 'tokens.json' \
               'htpasswd' '.htpasswd' '*.log' '.DS_Store'; do
      grep -qxF "$pat" "$gi" 2>/dev/null || \
        printf '%s\n' "$pat" >> "$gi" 2>/dev/null || true
    done
  fi
  # A corrupt opencode.json stops OpenCode from starting at all.
  # OpenCode config is JSONC: comments/trailing commas are legal and
  # must NOT be treated as corruption (that reverted user edits).
  if command -v python3 >/dev/null 2>&1; then
    local def='{
  "$schema": "https://opencode.ai/config.json"
}'
    protect_json_config "$PROJECT/opencode.json" "$STATE/opencode.json.bak" "$def"
    [ -e "$PROJECT/opencode.jsonc" ] && \
      protect_json_config "$PROJECT/opencode.jsonc" "$STATE/opencode.jsonc.bak" "$def"
    local cfg_dir="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
    mkdir -p "$cfg_dir" 2>/dev/null || true
    protect_json_config "$cfg_dir/opencode.json" \
      "$STATE/global-opencode.json.bak" "$def"
    [ -e "$cfg_dir/opencode.jsonc" ] && \
      protect_json_config "$cfg_dir/opencode.jsonc" \
        "$STATE/global-opencode.jsonc.bak" "$def"
    # Auth file: same quarantine/restore, but never while a live
    # tmux OpenCode may be writing it.
    local auth="$HOME/.local/share/opencode/auth.json"
    if [ -e "$auth" ] && ! { command -v tmux >/dev/null 2>&1 && \
         tmux has-session -t opencodefiles 2>/dev/null; }; then
      protect_json_config "$auth" "$STATE/auth.json.bak" '{}'
    fi
  fi
  if command -v git >/dev/null 2>&1; then
    if [ ! -d "$PROJECT/.git" ]; then
      git init -q -b main "$PROJECT" 2>/dev/null || git init -q "$PROJECT" 2>/dev/null || true
    fi
    # Commits from inside Debian need identity + safe.directory
    # (fake-root uid vs real ownership trips git's dubious-ownership
    # guard). Only fill in what is missing (audit 03 F-12).
    git config --global --get-all safe.directory 2>/dev/null | \
      grep -qxF "$PROJECT" || \
      git config --global --add safe.directory "$PROJECT" 2>/dev/null || true
    git config --global user.name >/dev/null 2>&1 || \
      git config --global user.name "OpenCode CLI" 2>/dev/null || true
    git config --global user.email >/dev/null 2>&1 || \
      git config --global user.email "opencode@localhost" 2>/dev/null || true
  fi
  return 0
}

weekly_apt_upgrade() {
  local stamp="$STATE/last-apt-upgrade" now
  now="$(date +%s)"
  if [ "$(stamp_age "$stamp")" -gt 604800 ]; then
    ui_header "Debian upgrade" "Weekly package upgrade"
    dns_repair_deep
    local total
    total="$(apt_dry_run_total_mb 100 upgrade -y)"
    is_uint "$total" || total=100
    ui_row run "Downloading Debian upgrade · $total MB"
    if apt_update_with_fallback && \
       apt_run_progress "Debian upgrade" "$total" 600 cache \
         apt-get "${APT_OPTS[@]}" -y upgrade; then
      atomic_echo "$now" "$stamp" || true
    else
      ui_row warn "Debian upgrade skipped — offline or error; continuing"
      # Back off a day instead of re-running the full upgrade on
      # every update call while offline.
      atomic_echo $((now - 518400)) "$stamp" || true
    fi
  fi
}

valid_version() {
  case "${1:-}" in
    [0-9]*.[0-9]*)
      case "$1" in *[!A-Za-z0-9.+-]*) return 1 ;; *) return 0 ;; esac
      ;;
    *) return 1 ;;
  esac
}

installed_version() {
  local cache="$STATE/opencode-version-cache"
  [ -x "$BIN" ] || return 0
  local key
  key="$(stat -c '%s-%Y-%i' "$BIN" 2>/dev/null)"
  if [ -n "$key" ] && [ -f "$cache" ] && [ "$(head -1 "$cache" 2>/dev/null)" = "$key" ]; then
    sed -n 2p "$cache"
    return 0
  fi
  local ver
  ver="$(timeout 10 "$BIN" --version 2>/dev/null | head -1 | awk '{print $NF}' | sed 's/^v//')"
  valid_version "$ver" || ver=""
  if [ -n "$ver" ] && [ -n "$key" ]; then
    printf '%s\n%s\n' "$key" "$ver" | atomic_write "$cache" || true
  fi
  printf '%s' "$ver"
}

latest_version() {
  # Throttled to one network check per 6h (force update bypasses via
  # OPENCODE_FORCE_LATEST=1): launch must not wait on the network.
  local cache="$STATE/latest-version-cache" now
  now="$(date +%s)"
  if [ "${OPENCODE_FORCE_LATEST:-0}" != "1" ] && [ -f "$cache" ]; then
    if [ "$(stamp_age "$cache")" -lt 21600 ]; then
      sed -n 2p "$cache"
      return 0
    fi
    # Stale: answer from cache now, refresh in background so the
    # launch never waits on the network (throttled to 1 attempt/h).
    if [ "$(stamp_age "$STATE/latest-refresh-attempt")" -ge 3600 ]; then
      atomic_echo "$now" "$STATE/latest-refresh-attempt" || true
      ( trap '' HUP
        v="$(curl -q -fsSL --proto '=https' --proto-redir '=https' \
          --connect-timeout 5 --max-time 12 \
          https://opencode.ai/update/api/latest/cli/npm 2>/dev/null \
          | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
        if valid_version "$v"; then
          printf '%s\n%s\n' "$(date +%s)" "$v" | atomic_write "$cache" || true
        fi
      ) >/dev/null 2>&1 &
    fi
    sed -n 2p "$cache"
    return 0
  fi
  local ver
  ver="$(curl -q -fsSL --proto '=https' --proto-redir '=https' \
    --connect-timeout 5 --max-time 12 \
    https://opencode.ai/update/api/latest/cli/npm 2>/dev/null \
    | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
  if valid_version "$ver"; then
    printf '%s\n%s\n' "$now" "$ver" | atomic_write "$cache" || true
    printf '%s' "$ver"
  elif [ -f "$cache" ]; then
    sed -n 2p "$cache"
  fi
}

BIN_OK_KEY=""
opencode_bin_ok() { # opencode_bin_ok [timeout-seconds]
  [ -x "$BIN" ] || return 1
  local sz key
  sz="$(stat -c%s "$BIN" 2>/dev/null || echo 0)"
  is_uint "$sz" && [ "$sz" -gt 1048576 ] || return 1
  key="$(stat -c '%s-%Y-%i' "$BIN" 2>/dev/null)"
  # Cache the verdict for this launch: cold proot/Bun starts are
  # slow and the probe used to run up to 6 times per launch.
  [ -n "$key" ] && [ "$key" = "$BIN_OK_KEY" ] && return 0
  # Cross-launch cache: same binary (size+mtime+inode) verified
  # within 24h needs no probe at all — faster OpenCode launch.
  if [ -n "$key" ] && [ -f "$STATE/bin-ok-cache" ] && \
     [ "$(head -1 "$STATE/bin-ok-cache" 2>/dev/null)" = "$key" ] && \
     [ "$(stamp_age "$STATE/bin-ok-cache")" -lt 86400 ]; then
    BIN_OK_KEY="$key"
    return 0
  fi
  if [ -w "$STATE" ]; then
    timeout "${1:-20}" "$BIN" --version >/dev/null 2>"$STATE/last-bin-error.log"
  else
    timeout "${1:-20}" "$BIN" --version >/dev/null 2>&1
  fi
  if [ $? -eq 0 ]; then
    BIN_OK_KEY="$key"
    [ -n "$key" ] && printf '%s\n' "$key" | \
      atomic_write "$STATE/bin-ok-cache" || true
    return 0
  fi
  return 1
}

arch_preflight() {
  # Wrong-arch rootfs (armhf/x86 vault or manual extract on an arm64
  # phone) used to download the arm64 binary and reinstall forever
  # with no diagnostic (audit 03 F-08).
  local uname_m dpkg_arch=""
  uname_m="$(uname -m 2>/dev/null || echo unknown)"
  command -v dpkg >/dev/null 2>&1 && \
    dpkg_arch="$(dpkg --print-architecture 2>/dev/null || true)"
  case "$uname_m" in
    aarch64|arm64)
      if [ -n "$dpkg_arch" ] && [ "$dpkg_arch" != "arm64" ]; then
        ui_error_card "Debian rootfs arch is $dpkg_arch, need arm64" "Run opencode-repair."
        return 1
      fi
      ;;
    x86_64|amd64)
      if [ -n "$dpkg_arch" ] && [ "$dpkg_arch" != "amd64" ]; then
        ui_error_card "Debian rootfs arch is $dpkg_arch, need amd64" "Run opencode-repair."
        return 1
      fi
      ;;
    armv7*|armv6*|armhf|armel|i686|i386)
      ui_error_card "Device/rootfs is $uname_m; OpenCode needs a 64-bit phone" "Run opencode-repair."
      return 1
      ;;
  esac
  return 0
}

install_opencode() {
  arch_preflight || return 1
  dns_repair_deep
  ui_header "Official OpenCode Web" "Latest release from opencode.ai"
  # Keep the working binary: a half-downloaded update must never brick
  # the app. Verified after install; auto-rollback on failure.
  local prev_dir="$STATE/opencode-prev" had_prev=0
  mkdir -p "$prev_dir"
  if opencode_bin_ok; then
    # Hardlink first: instant, no extra ~260MB, and the installer's
    # mv-over replaces the directory entry so the linked old inode
    # stays intact. Copy only when disk clearly allows it.
    rm -f "$prev_dir/opencode.tmp.$BASHPID" 2>/dev/null || true
    if cp -al "$BIN" "$prev_dir/opencode.tmp.$BASHPID" 2>/dev/null; then
      if [ "$prev_dir/opencode.tmp.$BASHPID" -ef "$prev_dir/opencode" ] 2>/dev/null; then
        rm -f "$prev_dir/opencode.tmp.$BASHPID"; had_prev=1
      else
        mv -f "$prev_dir/opencode.tmp.$BASHPID" "$prev_dir/opencode" && had_prev=1
      fi
    else
      local avail bin_kb
      avail="$(free_kb /root)"
      bin_kb=$(( $(stat -c%s "$BIN" 2>/dev/null || echo 0) / 1024 ))
      if is_uint "$avail" && [ "$avail" -gt $((bin_kb + 409600)) ] && \
         cp "$BIN" "$prev_dir/opencode.tmp.$BASHPID" 2>/dev/null; then
        mv -f "$prev_dir/opencode.tmp.$BASHPID" "$prev_dir/opencode" && had_prev=1
      else
        ui_row warn "Low disk space — updating without a rollback copy"
        rm -f "$prev_dir/opencode.tmp.$BASHPID" 2>/dev/null || true
      fi
    fi
  fi
  local ok=0 installer="$STATE/opencode-installer.sh"
  # Download-then-execute over HTTPS only, with an audit hash logged;
  # a truncated stream can never half-execute.
  install_once() {
    local tmp="$installer.tmp.$BASHPID" sz
    rm -f "$tmp" 2>/dev/null || true
    curl -q -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
      --connect-timeout 15 --max-time 120 \
      -o "$tmp" https://opencode.ai/v2/install || return 1
    sz="$(stat -c%s "$tmp" 2>/dev/null || echo 0)"
    is_uint "$sz" && [ "$sz" -gt 1024 ] || return 1
    head -1 "$tmp" | grep -qE '^#!.*(sh|bash)' || return 1
    mv -f "$tmp" "$installer" || return 1
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum "$installer" >> "$STATE/installer-hashes.log" 2>/dev/null || true
      tail -n 20 "$STATE/installer-hashes.log" 2>/dev/null | \
        atomic_write "$STATE/installer-hashes.log" || true
    fi
    # Pin installer env: a guest-image VERSION/registry must not
    # silently redirect the install.
    # Installer output captured to log; spinner + size on screen,
    # @@PROGRESS for the host dashboard. Never raw log spam.
    local ilog="$STATE/opencode-install.log" ipid itick=0 isz
    : > "$ilog" 2>/dev/null || ilog="/tmp/.oc-install.$BASHPID.log"
    env -u VERSION -u NPM_CONFIG_REGISTRY SHELL=/bin/bash \
      timeout 600 bash "$installer" --no-modify-path >> "$ilog" 2>&1 &
    ipid=$!
    while kill -0 "$ipid" 2>/dev/null; do
      itick=$((itick + 1))
      isz="$(stat -c%s "$BIN" 2>/dev/null || echo 0)"
      is_uint "$isz" || isz=0
      progress_emit "$(mb10_of_bytes "$isz")" 0 \
        "Official OpenCode Web (latest) · downloading"
      ui_progress_line "$itick" "Downloading OpenCode" \
        "$(mb10_of_bytes "$isz")" 0 "0.0"
      sleep 1
    done
    wait "$ipid" 2>/dev/null; local irc=$?
    ui_progress_clear
    if [ "$irc" != "0" ]; then
      grep -aiE 'error|failed|unable|cannot' "$ilog" 2>/dev/null | \
        tail -5 | sed 's/^/    /' || true
    fi
    return "$irc"
  }
  if retry install_once; then
    BIN_OK_KEY=""
    if opencode_bin_ok; then
      ok=1
    else
      ui_row warn "New OpenCode binary failed verification (see last-bin-error.log)"
    fi
  fi
  if [ "$ok" != "1" ]; then
    if [ "$had_prev" = "1" ] && [ -x "$prev_dir/opencode" ]; then
      mkdir -p "$HOME/.opencode/bin"
      rm -f "$BIN.tmp.$BASHPID" 2>/dev/null || true
      if cp "$prev_dir/opencode" "$BIN.tmp.$BASHPID" && \
         chmod +x "$BIN.tmp.$BASHPID" && \
         mv -f "$BIN.tmp.$BASHPID" "$BIN"; then
        BIN_OK_KEY=""
        rm -f "$STATE/opencode-version-cache" 2>/dev/null || true
        if opencode_bin_ok; then
          ui_row ok "Rolled back to previous working OpenCode $(installed_version)"
          return 0
        fi
      fi
    fi
    return 1
  fi
  rm -f "$STATE/opencode-version-cache" 2>/dev/null || true
  ui_row ok "OpenCode $(installed_version) ready"
  return 0
}

ensure_opencode() {
  local force="${1:-0}" cur latest rc=0 own_lock=1
  # One updater at a time; a second session just uses the current binary.
  if ! lock_acquire opencode-update; then
    own_lock=0
    # Wall-clock deadline, not an iteration count: opencode_bin_ok
    # can take its full 20s probe timeout per pass, so 150 passes
    # was up to ~55 minutes, not the intended ~5 (audit 07 M6).
    # Each probe is also capped at the time remaining.
    local deadline=$(( $(date +%s) + 300 )) remaining probe_timeout
    while :; do
      remaining=$((deadline - $(date +%s)))
      [ "$remaining" -le 0 ] && break
      probe_timeout=20
      [ "$remaining" -lt 20 ] && probe_timeout="$remaining"
      opencode_bin_ok "$probe_timeout" && return 0
      remaining=$((deadline - $(date +%s)))
      [ "$remaining" -le 0 ] && break
      if [ "$remaining" -lt 2 ]; then sleep "$remaining"; else sleep 2; fi
      if lock_acquire opencode-update; then own_lock=1; break; fi
    done
    if [ "$own_lock" != "1" ]; then
      ui_error_card "Another OpenCode update is still running" "Reopen in a minute."
      return 1
    fi
  fi
  cur="$(installed_version || true)"
  latest=""
  if [ "$force" = "1" ]; then
    latest="$(OPENCODE_FORCE_LATEST=1 latest_version || true)"
  elif [ "${UPDATE_CHECK:-1}" = "1" ]; then
    latest="$(latest_version || true)"
  fi
  valid_version "$latest" || latest=""
  # Disk guard: skip the update (keep working version) rather than
  # fail mid-install. ~260MB binary + download/extract headroom.
  local avail; avail="$(free_kb /root)"
  if [ "$force" != "1" ] && [ -n "$cur" ] && opencode_bin_ok && is_uint "$avail" && [ "$avail" -lt 921600 ]; then
    ui_row warn "Low disk space — skipping update check (opencode-clean)"
    [ "$own_lock" = "1" ] && lock_release opencode-update
    touch "$STATE/installed"
    return 0
  fi
  if [ -n "$cur" ] && ! opencode_bin_ok; then
    ui_row warn "Installed OpenCode binary is broken — reinstalling"
    rm -f "$STATE/opencode-version-cache" 2>/dev/null || true
    install_opencode || rc=1
  elif [ -z "$cur" ]; then
    if opencode_bin_ok; then
      ui_row ok "OpenCode binary OK (version unknown)"
    else
      install_opencode || rc=1
    fi
  elif [ "$force" = "1" ]; then
    ui_row run "Force update · $cur → ${latest:-unknown}"
    install_opencode || rc=1
  elif [ -n "$latest" ] && [ "$latest" != "$cur" ] && \
       [ "$latest" = "${latest%%-*}" ] && \
       [ "$(printf '%s\n%s\n' "$cur" "$latest" | sort -V | tail -1)" = "$latest" ]; then
    ui_row run "OpenCode update $cur → $latest — updating"
    if ! install_opencode; then
      # Never swallow this: if rollback also failed the binary is
      # broken and must not be exec'd as if the update succeeded.
      if opencode_bin_ok; then
        ui_row warn "Update failed — continuing with $cur"
      else
        ui_error_card "OpenCode update broke the install; rollback failed" "Reopen the app to repair."
        rc=1
      fi
    fi
  else
    ui_row ok "OpenCode $cur is up to date"
  fi
  [ "$own_lock" = "1" ] && lock_release opencode-update
  if [ "$rc" = "0" ]; then
    # 'installed' must mean a verified working binary, not just
    # "ensure ran" (audit 03 F-17).
    if opencode_bin_ok; then
      touch "$STATE/installed"
    else
      ui_error_card "OpenCode binary is not working" "Not marking installed. Reopen to repair."
      rc=1
    fi
  fi
  return "$rc"
}


pane_has_children() { # pane_has_children <pid>: fail-safe (claims
                      # children exist) when /proc is unreadable, so
                      # callers never treat a live pane as idle.
  is_uint "${1:-}" || return 0
  [ -r /proc/self/status ] || return 0
  local found
  found="$(grep -l "^PPid:[[:space:]]*${1}$" /proc/[0-9]*/status \
             2>/dev/null | head -1)"
  [ -n "$found" ]
}

read_prompt_pane() { # Echoes the pane id iff the session's only
  # pane is the wrapper bash sitting at the "Press Enter to close"
  # read prompt after a clean OpenCode exit in THIS session
  # (audit 07 M4). Every check must pass, so a live OpenCode can
  # never be respawned over: pane not dead, foreground command is
  # the wrapper shell, the wrapper has no child process (OpenCode
  # running, even mid tool-call, is always its child; the read
  # builtin has none), and a clean-exit (rc=0) record exists that
  # is not older than the session and not future-dated. A crash
  # exit (rc!=0) keeps its output visible at the prompt instead.
  local panes pane_id pane_dead pane_cmd_name pane_pid extra
  local session_created exit_rc exit_at now
  panes="$(tmux list-panes -t opencodefiles \
             -F '#{pane_id} #{pane_dead} #{pane_current_command} #{pane_pid}' \
             2>/dev/null || true)"
  [ -n "$panes" ] || return 1
  case "$panes" in *$'\n'*) return 1 ;; esac # exactly one pane
  read -r pane_id pane_dead pane_cmd_name pane_pid extra <<< "$panes"
  [ -z "${extra:-}" ] || return 1
  [ "$pane_dead" = "0" ] || return 1
  case "$pane_cmd_name" in bash|sh|-bash|-sh) ;; *) return 1 ;; esac
  is_uint "$pane_pid" || return 1
  kill -0 "$pane_pid" 2>/dev/null || return 1
  pane_has_children "$pane_pid" && return 1
  [ -f "$STATE/last-opencode-exit" ] || return 1
  read -r exit_rc exit_at extra < "$STATE/last-opencode-exit" || return 1
  [ "$exit_rc" = "0" ] || return 1
  is_uint "$exit_at" || return 1
  session_created="$(tmux display-message -p -t opencodefiles \
                       '#{session_created}' 2>/dev/null || true)"
  is_uint "$session_created" || return 1
  now="$(date +%s)"
  [ "$exit_at" -ge "$session_created" ] || return 1
  [ "$exit_at" -le "$now" ] || return 1
  printf '%s' "$pane_id"
}

network_direct() {
  # Direct connection always (public-IP/Tor system removed):
  # make sure no proxy vars survive into OpenCode or the shell.
  unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY \
        no_proxy NO_PROXY
  ui_row info "Network · direct connection"
  return 0
}


# --- OpenCode Web server (default launch; v2.6.0 hardened) ---
# The app opens the official OpenCode web UI in a WebView; this
# terminal (behind it) runs the managed OpenCode service bound to
# localhost only, password-protected, and publishes a fresh one-time
# pair link for the WebView to redeem itself. Pair codes expire in
# 5 minutes and work once (proven against the real v2.6.7 binary),
# so the watchdog republishes a fresh link every 4 minutes and
# whenever the app asks via web-repair-request — a healthy server
# must never strand the app on "No OpenCode server found" with a
# consumed/expired code. Password/pair code are never logged.
WEB_HOST="127.0.0.1"
WEB_PORT="${OPENCODE_WEB_PORT:-4096}"
is_uint "$WEB_PORT" || WEB_PORT="4096"
WEB_URL="http://127.0.0.1:$WEB_PORT"
WEB_PASSWORD=""
WEB_CHILD_PID=""
WEB_GEN=0

web_log() { # secret-free backend log, rotated; view: opencode-web logs
  local f="$STATE/web.log" sz=0
  mkdir -p "$STATE" 2>/dev/null || return 0
  sz="$(stat -c%s "$f" 2>/dev/null || echo 0)"
  if is_uint "$sz" && [ "$sz" -gt 262144 ]; then
    tail -n 200 "$f" > "$f.tmp.$BASHPID" 2>/dev/null \
      && mv -f "$f.tmp.$BASHPID" "$f" 2>/dev/null || rm -f "$f.tmp.$BASHPID"
  fi
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo now)" \
    "$*" >> "$f" 2>/dev/null || true
  return 0
}

web_password() {
  local f="$STATE/web-password" pw="" marker="$STATE/web-password-v260"
  mkdir -p "$STATE" 2>/dev/null || return 1
  if [ -s "$f" ] && [ -f "$marker" ]; then
    pw="$(head -1 "$f" 2>/dev/null | tr -d '\r\n')"
    # Strict charset: a crafted/corrupt file must never reach curl
    # config or service config (audit 05).
    case "$pw" in
      *[!A-Za-z0-9_-]*|'') pw="" ;;
      *) [ "${#pw}" -ge 32 ] || pw="" ;;
    esac
    if [ -n "$pw" ]; then
      chmod 600 "$f" 2>/dev/null || true
      WEB_PASSWORD="$pw"; return 0
    fi
  fi
  # First v2.6.0 launch rotates the password once: older vault
  # snapshots could contain OpenCode's own service.json copy.
  pw="$(head -c 24 /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')"
  if [ "${#pw}" -lt 32 ]; then
    pw="$(printf '%s-%s-%s' "$(date +%s%N 2>/dev/null || date +%s)" "$BASHPID" "$RANDOM$RANDOM" | \
          sha256sum 2>/dev/null | cut -c1-48)"
  fi
  [ "${#pw}" -ge 32 ] || return 1
  printf '%s\n' "$pw" | atomic_write "$f" || return 1
  chmod 600 "$f" 2>/dev/null || true
  atomic_echo "rotated" "$marker" || true
  WEB_PASSWORD="$pw"
  web_log "web password rotated (v2.6.0 one-time)"
  return 0
}

web_health() { # API identity probe: basic-auth /api/info must answer
               # with the OpenCode version marker, not just any 200
               # (a port-squatter must not pass or harvest trust).
  local body=""
  [ -n "$WEB_PASSWORD" ] || web_password || return 1
  command -v curl >/dev/null 2>&1 || return 1
  body="$(printf 'user = "opencode:%s"\n' "$WEB_PASSWORD" | \
    curl -q -K - -fsS --max-time 3 "$WEB_URL/api/info" 2>/dev/null)" || return 1
  case "$body" in *'"version"'*'"capabilities"'*) return 0 ;; *) return 1 ;; esac
}

web_health_spa() { # the real web shell must be serving, not only API
  local body=""
  command -v curl >/dev/null 2>&1 || return 1
  body="$(curl -fsS --max-time 3 "$WEB_URL/" 2>/dev/null)" || return 1
  case "$body" in *'shell-skeleton'*) : ;; *) return 1 ;; esac
  case "$body" in *'boot.js'*) return 0 ;; *) return 1 ;; esac
}

web_health_full() { web_health && web_health_spa; }

web_kill_stale() { # kill any previous serve on our port
  local d pid cmd tok has_serve has_port has_oc has_service killed=0 i
  for d in /proc/[0-9]*; do
    pid="${d#/proc/}"
    [ "$pid" = "$$" ] && continue
    [ "$pid" = "$BASHPID" ] && continue
    cmd="$({ tr '\0' ' ' < "$d/cmdline"; } 2>/dev/null || true)"
    [ -n "$cmd" ] || continue
    has_serve=0; has_port=0; has_oc=0; has_service=0
    for tok in $cmd; do
      case "$tok" in
        serve) has_serve=1 ;;
        --service) has_service=1 ;;
        "$WEB_PORT"|"--port=$WEB_PORT") has_port=1 ;;
        opencode|*/opencode|"$BIN") has_oc=1 ;;
      esac
    done
    if [ "$has_oc" = "1" ] && [ "$has_serve" = "1" ] && \
       { [ "$has_port" = "1" ] || [ "$has_service" = "1" ]; }; then
      kill -TERM "$pid" 2>/dev/null && killed=1
    fi
  done
  if [ "$killed" = "1" ]; then
    web_log "killed stale serve process(es) on port $WEB_PORT"
    i=0; while [ "$i" -lt 10 ]; do web_health || break; i=$((i+1)); sleep 0.5; done
  fi
  rm -f "$STATE/web-ready" "$STATE/web-server.pid" 2>/dev/null || true
  return 0
}

web_service_configure() { # managed service: localhost + fixed pw
  local cfg="" rc=0
  cfg="$("$BIN" service get 2>/dev/null || true)"
  case "$cfg" in *'"port": '"$WEB_PORT"*|*'"port":'"$WEB_PORT"*) : ;; *)
    "$BIN" service set port "$WEB_PORT" >/dev/null 2>&1; rc=$?
    [ "$rc" = "0" ] || { web_log "service set port failed rc=$rc"; return 1; } ;; esac
  case "$cfg" in *'"hostname": "127.0.0.1"'*|*'"hostname":"127.0.0.1"'*) : ;; *)
    "$BIN" service set hostname "$WEB_HOST" >/dev/null 2>&1; rc=$?
    [ "$rc" = "0" ] || { web_log "service set hostname failed rc=$rc"; return 1; } ;; esac
  # service set stops the server; only set password when it differs.
  if [ "$("$BIN" service get password 2>/dev/null || true)" != "$WEB_PASSWORD" ]; then
    "$BIN" service set password "$WEB_PASSWORD" >/dev/null 2>&1; rc=$?
    [ "$rc" = "0" ] || { web_log "service set password failed rc=$rc"; return 1; }
  fi
  return 0
}

web_mint_pair_code() { # POST /api/pair (Basic auth) -> code on stdout
  # Works in every server mode; no CLI/daemon needed (the CLI pair
  # command auto-starts a daemon and must never run here).
  local body code
  body="$(printf 'user = "opencode:%s"\n' "$WEB_PASSWORD" | \
    curl -q -K - -fsS --max-time 5 -X POST "$WEB_URL/api/pair" 2>/dev/null)" || return 1
  code="$(printf '%s' "$body" | sed -n 's/.*"code"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9_-]*\)".*/\1/p' | head -1)"
  [ -n "$code" ] && [ "${#code}" -ge 8 ] || return 1
  printf '%s' "$code"
}

web_pair_publish() { # fresh one-time pair code -> web-pair-url (600)
  local code
  code="$(web_mint_pair_code)" || return 1
  # SPA redeems #pair=CODE itself (fetch /auth/connect/CODE, stores
  # session token in localStorage). Never log the code/URL.
  printf '%s/#pair=%s\n' "$WEB_URL" "$code" | atomic_write "$STATE/web-pair-url" || return 1
  chmod 600 "$STATE/web-pair-url" 2>/dev/null || true
  return 0
}

# Canary: prove the exact flow the SPA needs before publishing
# ready — mint a code, redeem it, then run the SPA's authenticated
# first reads with the redeemed token and verify the server's
# project directory is ~/opencodefiles (managed-service mode
# silently served $HOME instead; plain serve keeps our cwd).
web_canary() {
  local code body token loc
  code="$(web_mint_pair_code)" || return 1
  body="$(curl -fsS --max-time 5 -H 'Accept: application/json' \
    "$WEB_URL/auth/connect/$code" 2>/dev/null)" || return 1
  token="$(printf '%s' "$body" | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
  [ -n "$token" ] || return 1
  printf 'user = "opencode:%s"\n' "$token" | \
    curl -q -K - -fsS --max-time 5 -o /dev/null "$WEB_URL/api/project" 2>/dev/null || return 1
  loc="$(printf 'user = "opencode:%s"\n' "$token" | \
    curl -q -K - -fsS --max-time 5 "$WEB_URL/api/location" 2>/dev/null)" || return 1
  case "$loc" in *'"directory":"'"$PROJECT"'"'*) return 0 ;; *) return 1 ;; esac
}
web_publish_ready() { # pair first, then ready (Java contract)
  local reason="${1:-start}" ver=""
  web_pair_publish || return 1
  WEB_GEN=$((WEB_GEN+1))
  ver="$(installed_version 2>/dev/null || true)"
  { echo "$WEB_URL"; echo "ready_at=$(date +%s)"; echo "auth=pair";
    echo "gen=$WEB_GEN"; echo "version=$ver"; echo "reason=$reason";
    echo "boot=$$-$(date +%s)"; } | \
    atomic_write "$STATE/web-ready" || return 1
  web_log "web ready gen=$WEB_GEN reason=$reason version=${ver:-unknown}"
  return 0
}

# Fallback pair publish: CLI pair, or ?password= if that fails.
# Used at fallback start, on refresh, and for repair requests —
# a pair repair in fallback must NEVER restart a healthy server
# (H2: the /api/pair mint is exactly what is broken there).
web_fallback_publish_pair() { # $1 = reason
  local reason="${1:-fallback}" out code ver=""
  out="$("$BIN" pair 2>/dev/null || true)"
  code="$(printf '%s' "$out" | sed -n 's|.*/auth/connect/\([A-Za-z0-9_-]*\).*|\1|p' | head -1)"
  if [ -z "$code" ]; then
    printf '%s/?password=%s\n' "$WEB_URL" "$WEB_PASSWORD" | \
      atomic_write "$STATE/web-pair-url" || return 1
  else
    printf '%s/#pair=%s\n' "$WEB_URL" "$code" | \
      atomic_write "$STATE/web-pair-url" || return 1
  fi
  chmod 600 "$STATE/web-pair-url" 2>/dev/null || true
  WEB_GEN=$((WEB_GEN+1))
  ver="$(installed_version 2>/dev/null || true)"
  { echo "$WEB_URL"; echo "ready_at=$(date +%s)"; echo "auth=pair";
    echo "gen=$WEB_GEN"; echo "version=$ver"; echo "reason=$reason";
    echo "boot=$$-$(date +%s)"; } | \
    atomic_write "$STATE/web-ready" || return 1
  web_log "web ready gen=$WEB_GEN reason=$reason (fallback)"
  return 0
}

# Repair channel: the app writes one enum word (pair|restart) when
# the SPA shows a connect/no-server page. Consume-before-act, rate
# limited, never evaluated. $1 = primary|fallback.
# Returns: 0 pair published, 2 restart requested by app,
# 3 failure restart needed, 4 rate-limited, 1 nothing/invalid.
web_repair_poll() {
  local mode="${1:-primary}" req="$STATE/web-repair-request" action="" now=0 last=0
  [ -f "$req" ] || return 1
  action="$(head -1 "$req" 2>/dev/null | tr -d ' \r\n')"
  rm -f "$req" 2>/dev/null || true
  case "$action" in pair|restart) : ;; *)
    web_log "repair request ignored (invalid action)"; return 1 ;; esac
  now="$(date +%s)"; last="$(cat "$STATE/web-repair-last" 2>/dev/null || echo 0)"
  is_uint "$last" || last=0
  if [ $((now-last)) -lt 8 ]; then
    web_log "repair request rate-limited (action=$action)"
    return 4
  fi
  atomic_echo "$now" "$STATE/web-repair-last" || true
  case "$action" in
    pair)
      if [ "$mode" = "fallback" ]; then
        if web_health_full && web_fallback_publish_pair repair; then
          web_log "repair request honoured (fresh fallback pair)"
          return 0
        fi
        if web_health_full; then
          web_log "fallback pair publish failed; server healthy, not restarting"
          return 4
        fi
        web_log "repair pair failed and server unhealthy; restarting"
        return 3
      fi
      if web_health_full && web_publish_ready repair; then
        web_log "repair request honoured (fresh pair published)"
        return 0
      fi
      web_log "repair pair failed; restarting service"
      return 3 ;;
    restart)
      web_log "repair request honoured (service restart)"
      return 2 ;;
  esac
}

web_serve_watchdog() { # foreground serve + API pair + self-healing
  # Plain `serve` in this tmux pane: cwd stays ~/opencodefiles
  # (managed-service mode forces $HOME), the process is waitable,
  # and pair codes are minted via POST /api/pair. The daemon from
  # older versions is stopped once so it cannot squat the port.
  web_password || { ui_error_card "Cannot create web password" "Check disk space, reopen."; return 1; }
  mkdir -p "$STATE" "$PROJECT" 2>/dev/null || true
  cd "$PROJECT" 2>/dev/null || cd "$HOME" || return 1
  atomic_echo "$WEB_URL" "$STATE/web-url" || true
  rm -f "$STATE/web-pair-url" "$STATE/web-repair-request" 2>/dev/null || true
  ui_header "OpenCode" "Your coding agent, on your phone"
  ui_kv "Web" "$WEB_URL · on-device only"
  ui_kv "Pairing" "automatic"
  printf '\n'
  WEB_STOP=0
  trap 'WEB_STOP=1; [ -n "$WEB_CHILD_PID" ] && kill "$WEB_CHILD_PID" 2>/dev/null; rm -f "$STATE/web-ready" "$STATE/web-pair-url" 2>/dev/null' INT TERM
  "$BIN" service stop >/dev/null 2>&1 || true
  if [ "$(stat -c%s "$STATE/web-server.log" 2>/dev/null || echo 0)" -gt 524288 ]; then
    tail -n 200 "$STATE/web-server.log" > "$STATE/web-server.log.tmp" 2>/dev/null \
      && mv -f "$STATE/web-server.log.tmp" "$STATE/web-server.log" 2>/dev/null || true
  fi
  local backoff=1 i fails=0 restarts=0 window_start=0 rc=0
  window_start="$(date +%s)"
  while [ "$WEB_STOP" = "0" ]; do
    rm -f "$STATE/web-ready" "$STATE/web-pair-url" 2>/dev/null || true
    web_kill_stale # daemon/foreground serve from older versions
    ( trap '' HUP
      OPENCODE_PASSWORD="$WEB_PASSWORD" \
      OPENCODE_SERVER_PASSWORD="$WEB_PASSWORD" \
      OPENCODE_SERVER_USERNAME="opencode" \
        exec "$BIN" serve --hostname "$WEB_HOST" --port "$WEB_PORT" \
        >> "$STATE/web-server.log" 2>&1 ) &
    WEB_CHILD_PID=$!
    atomic_echo "$WEB_CHILD_PID" "$STATE/web-server.pid" || true
    i=0
    while [ "$i" -lt 45 ] && kill -0 "$WEB_CHILD_PID" 2>/dev/null \
          && ! web_health_full; do i=$((i+1)); sleep 1; done
    if ! kill -0 "$WEB_CHILD_PID" 2>/dev/null || ! web_health_full \
       || ! web_canary; then
      fails=$((fails+1))
      web_log "serve start/canary failed (fail $fails)"
      kill "$WEB_CHILD_PID" 2>/dev/null || true
      wait "$WEB_CHILD_PID" 2>/dev/null; rc=$?
      WEB_CHILD_PID=""
      if [ "$fails" -ge 3 ]; then
        web_log "foreground serve failing; service fallback"
        web_service_fallback; return $?
      fi
      ui_row warn "OpenCode Web not responding — retrying in ${backoff}s"
      sleep "$backoff"; backoff=$((backoff * 2)); [ "$backoff" -gt 30 ] && backoff=30
      continue
    fi
    backoff=1; fails=0
    if ! web_publish_ready start; then
      web_log "pair publish failed on healthy server; service fallback"
      kill "$WEB_CHILD_PID" 2>/dev/null || true
      wait "$WEB_CHILD_PID" 2>/dev/null || true
      WEB_CHILD_PID=""
      web_service_fallback; return $?
    fi
    rm -f "$STATE/web-repair-request" 2>/dev/null || true
    ui_row ok "OpenCode Web running · auto-paired"
    # Monitor: repair requests every 2s, health every ~6s with
    # 3-failure hysteresis (one slow probe under proot load must
    # not nuke a working page), pair refresh every 240s (codes
    # expire in 300s; the app only loads a fresh pair when it
    # actually needs one), restart if the server process dies.
    local tick=0 health_fails=0 repair_rc=0 now=0 restart=0 last_pair_at=0
    last_pair_at="$(date +%s)"
    while [ "$WEB_STOP" = "0" ] && kill -0 "$WEB_CHILD_PID" 2>/dev/null; do
      sleep 2; tick=$((tick+1))
      web_repair_poll primary; repair_rc=$?
      if [ "$repair_rc" = "2" ]; then restart=2; break; fi
      if [ "$repair_rc" = "3" ]; then restart=1; break; fi
      now="$(date +%s)"
      if [ "$repair_rc" = "0" ]; then last_pair_at="$now"; fi
      if [ $((now-last_pair_at)) -ge 240 ]; then
        if web_publish_ready refresh; then last_pair_at="$(date +%s)";
        else web_log "pair refresh failed"; last_pair_at=$((now-180)); fi
      fi
      if [ $((tick % 3)) = "0" ]; then
        if web_health_full; then
          health_fails=0
        else
          health_fails=$((health_fails+1))
          web_log "health check failed ($health_fails/3)"
          if [ "$health_fails" -ge 3 ]; then restart=1; break; fi
        fi
      fi
    done
    kill "$WEB_CHILD_PID" 2>/dev/null || true
    wait "$WEB_CHILD_PID" 2>/dev/null; rc=$?
    WEB_CHILD_PID=""
    [ "$WEB_STOP" = "1" ] && break
    # Circuit breaker: 6 restarts in 10 minutes -> service fallback,
    # which keeps the app usable instead of a restart loop.
    now="$(date +%s)"
    if [ $((now-window_start)) -gt 600 ]; then window_start="$now"; restarts=0; fi
    # App/user-requested restarts (restart=2) never trip the breaker
    # into wrong-cwd fallback; only crash/health failures count.
    if [ "$restart" != "2" ]; then restarts=$((restarts+1)); fi
    ui_row warn "OpenCode Web stopped — restarting"
    web_log "serve restart $restarts in window (rc=$rc restart=$restart)"
    rm -f "$STATE/web-ready" "$STATE/web-pair-url" 2>/dev/null || true
    if [ "$restarts" -ge 6 ]; then
      web_log "circuit breaker: too many restarts, service fallback"
      web_service_fallback; return $?
    fi
    sleep 1
  done
  trap - INT TERM
  return 130
}

# Fallback for binaries without /api/pair: managed service + CLI
# pair (the v2.5.0 path), still with repair channel + hysteresis
# via the shared monitor contract (pair refresh by CLI mint).
web_service_fallback() {
  local backoff=1 i fails=0
  ui_row warn "Pairing API unavailable — service fallback"
  web_log "entering service fallback mode"
  while [ "${WEB_STOP:-0}" = "0" ]; do
    if ! web_health_full; then
      rm -f "$STATE/web-ready" "$STATE/web-pair-url" 2>/dev/null || true
      web_kill_stale
      if ! web_service_configure || ! "$BIN" service start >/dev/null 2>&1; then
        fails=$((fails+1))
        [ "$fails" -ge 5 ] && return 1
        sleep "$backoff"; backoff=$((backoff * 2)); [ "$backoff" -gt 30 ] && backoff=30
        continue
      fi
      i=0; while [ "$i" -lt 30 ] && ! web_health_full; do i=$((i+1)); sleep 1; done
      if ! web_health_full; then
        fails=$((fails+1))
        [ "$fails" -ge 5 ] && return 1
        sleep "$backoff"; continue
      fi
    fi
    fails=0; backoff=1
    if ! web_fallback_publish_pair fallback; then
      web_log "fallback pair publish failed; retrying"
      sleep "$backoff"; continue
    fi
    rm -f "$STATE/web-repair-request" 2>/dev/null || true
    ui_row ok "OpenCode Web running · auto-paired (fallback)"
    local tick=0 health_fails=0 repair_rc=0 now=0 last_pair_at=0
    last_pair_at="$(date +%s)"
    while [ "$WEB_STOP" = "0" ]; do
      sleep 2; tick=$((tick+1))
      web_repair_poll fallback; repair_rc=$?
      if [ "$repair_rc" = "2" ] || [ "$repair_rc" = "3" ]; then break; fi
      now="$(date +%s)"
      if [ "$repair_rc" = "0" ]; then last_pair_at="$now"; fi
      if [ $((now-last_pair_at)) -ge 240 ]; then
        if web_fallback_publish_pair refresh; then last_pair_at="$(date +%s)";
        else last_pair_at=$((now-180)); fi
      fi
      if [ $((tick % 3)) = "0" ]; then
        if web_health_full; then health_fails=0
        else
          health_fails=$((health_fails+1))
          [ "$health_fails" -ge 3 ] && break
        fi
      fi
    done
    [ "$WEB_STOP" = "1" ] && break
    "$BIN" service stop >/dev/null 2>&1 || true
  if [ "$(stat -c%s "$STATE/web-server.log" 2>/dev/null || echo 0)" -gt 524288 ]; then
    tail -n 200 "$STATE/web-server.log" > "$STATE/web-server.log.tmp" 2>/dev/null \
      && mv -f "$STATE/web-server.log.tmp" "$STATE/web-server.log" 2>/dev/null || true
  fi
    rm -f "$STATE/web-ready" "$STATE/web-pair-url" 2>/dev/null || true
    sleep 1
  done
  return 130
}
web_status_cmd() {
  web_password >/dev/null 2>&1 || true
  ui_header "OpenCode Web" "Local server status"
  if web_health_full; then ui_kv "Server" "running · $WEB_URL"
  elif web_health; then ui_kv "Server" "API up, web shell not answering"
  else ui_kv "Server" "not running"; fi
  if [ -f "$STATE/web-ready" ]; then
    ui_kv "Ready file" "$(tr '\n' ' ' < "$STATE/web-ready" 2>/dev/null)"
  else ui_kv "Ready file" "absent"; fi
  ui_kv "Pairing" "automatic · refreshed every 4 min"
  ui_kv "Logs" "opencode-web logs"
  printf '\n'
}

web_restart_cmd() {
  mkdir -p "$STATE" 2>/dev/null || true
  atomic_echo "restart" "$STATE/web-repair-request" || return 1
  ui_row ok "Restart requested — the watchdog will restart OpenCode Web"
  ui_hint "Reopen the app; pairing is automatic."
}

web_pair_cmd() {
  mkdir -p "$STATE" 2>/dev/null || true
  atomic_echo "pair" "$STATE/web-repair-request" || return 1
  ui_row ok "Fresh pairing requested"
  ui_hint "Reopen the app; it pairs automatically."
}

web_logs_cmd() {
  ui_header "OpenCode Web logs" "Backend only · no secrets"
  if [ -f "$STATE/web.log" ]; then tail -n 60 "$STATE/web.log"
  else ui_hint "No web log yet — open the app once."; fi
  printf '\n'
}
inside_status() {
  local ver latest mirror disk_kb
  ver="$(installed_version 2>/dev/null || true)"
  latest="$(sed -n 2p "$STATE/latest-version-cache" 2>/dev/null || true)"
  mirror="$(apt_sources_label 2>/dev/null || true)"
  disk_kb="$(free_kb /root 2>/dev/null || echo 0)"
  ui_header "OpenCode Web" "Debian · ~/opencodefiles"
  if [ -n "$ver" ]; then
    ui_kv "OpenCode" "$ver${latest:+ · latest $latest}"
  else
    ui_kv "OpenCode" "not installed"
  fi
  if core_tools_ok; then ui_kv "Core tools" "ready"; else ui_kv "Core tools" "missing"; fi
  if pack_tools_ok; then ui_kv "Python+Node" "ready"
  elif [ -f "$STATE/tools-v4-installed" ]; then ui_kv "Python+Node" "repairing"
  else ui_kv "Python+Node" "background install"; fi
  if command -v gcc >/dev/null 2>&1; then ui_kv "Dev pack" "ready"; else ui_kv "Dev pack" "opencode-tools"; fi
  ui_kv "Mirror" "${mirror:-default}"
  ui_kv "Network" "direct"
  web_password >/dev/null 2>&1 || true
  if web_health_full; then ui_kv "Web" "running · $WEB_URL · auto-paired"
  elif [ -f "$STATE/web-ready" ]; then ui_kv "Web" "starting/repairing · $WEB_URL"
  else ui_kv "Web" "starts on open · $WEB_URL"; fi
  if is_uint "$disk_kb"; then
    ui_kv "Free disk" "$((disk_kb / 1024)) MB"
  fi
  if command -v tmux >/dev/null 2>&1 && \
     tmux has-session -t opencodefiles 2>/dev/null; then
    ui_kv "Session" "running (reopen reattaches)"
  else
    ui_kv "Session" "starts on open"
  fi
  printf '\n'
}
inside_health() {
  local bad=0
  ui_header "Health" "OpenCode Web inside Debian"
  if opencode_bin_ok; then ui_row ok "OpenCode binary works"
  else ui_row err "OpenCode binary broken"; bad=1; fi
  if core_tools_ok; then ui_row ok "Core tools present"
  else ui_row err "Core tools missing"; bad=1; fi
  if [ -d "$PROJECT" ]; then ui_row ok "Project ~/opencodefiles"
  else ui_row err "Project missing"; bad=1; fi
  if [ -f "$HOME/.tmux.conf" ] && grep -q 'mouse on' "$HOME/.tmux.conf" 2>/dev/null; then
    ui_row ok "Touch/mouse enabled"
  else
    ui_row warn "Touch config will apply on next launch"
  fi
  local avail; avail="$(free_kb /root 2>/dev/null || echo 0)"
  if is_uint "$avail" && [ "$avail" -lt 307200 ]; then
    ui_row warn "Low disk space — run opencode-clean"
  else
    ui_row ok "Disk space OK"
  fi
  printf '\n'
  [ "$bad" = "0" ] && ui_hint "All good. Reopen the app to launch OpenCode." \
    || ui_hint "Reopen the app — setup repairs automatically."
  printf '\n'
  return "$bad"
}
inside_help() {
  ui_header "OpenCode Web" "Commands inside Debian"
  ui_kv "run / oc" "OpenCode Web in ~/opencodefiles (default)"
  ui_kv "cli" "OpenCode terminal TUI (oc cli)"
  ui_kv "shell" "Debian shell with modern prompt"
  ui_kv "status" "version, tools, mirror, disk"
  ui_kv "health" "quick self-check card"
  ui_kv "tools" "install full dev pack"
  ui_kv "update" "force OpenCode + Debian update"
  ui_kv "export" "zip project to Downloads"
  ui_kv "web-status" "local web server status"
  ui_kv "web-restart" "restart web server (auto re-pair)"
  ui_kv "web-logs" "web backend log (no secrets)"
  ui_kv "version" "print OpenCode version"
  printf '\n'
  ui_hint "Touch: tap = click + keyboard · double-tap = keyboard"
  ui_hint "Long-press = menu · two-finger tap = right-click"
  printf '\n'
}

# --- version probe: side-effect-free and fast (audit 03 F-10) ---
# Host health checks call this on the launch path; it must never
# apt-install, network-check, update, or touch markers.
case "$MODE" in
  version|ping)
    if [ "$MODE" = "ping" ]; then
      echo "ok"
      exit 0
    fi
    if [ ! -x "$BIN" ]; then
      ui_error_card "OpenCode not installed" "Reopen the app — setup resumes."
      exit 1
    fi
    _out="$(timeout 5 "$BIN" --version 2>/dev/null)"; _rc=$?
    if [ "$_rc" -ne 0 ] || [ -z "$_out" ]; then
      ui_error_card "OpenCode binary not working" "Reopen the app to repair."
      exit 1
    fi
    if [ "$UI_TTY" = "1" ]; then
      ui_header "OpenCode Web" "Official release · Debian"
      ui_kv "Version" "${_out%%$'\n'*}"
      printf '\n'
    else
      printf '%s\n' "${_out%%$'\n'*}"
    fi
    exit 0
    ;;
esac

if ! mkdir -p "$STATE" "$PROJECT" 2>/dev/null || [ ! -d "$STATE" ] || [ ! -d "$PROJECT" ]; then
  ui_error_card "State/project directory is not usable" \
    "Rename it and reopen. Your vault /sdcard/.opencode-cli is untouched."
  fail_pause
  exit 1
fi
# Lets the host distinguish "proot rejected the login options"
# (inside.sh never started) from a real OpenCode/shell exit.
touch "$STATE/.inside-started" 2>/dev/null || true
dns_repair_fast
cd "$PROJECT" 2>/dev/null || cd "$HOME" 2>/dev/null || true

# Default launch is Web; TUI only on explicit cli request.
# run [web] -> web · run cli [args] / cli [args] / run <args> -> TUI
CLI_MODE=0
case "$MODE" in
  web) MODE="run" ;;
  cli|opencode-cli) MODE="run"; CLI_MODE=1 ;;
  run)
    case "${1:-}" in
      web) shift ;;
      cli) CLI_MODE=1; shift ;;
      "") ;;
      *) CLI_MODE=1 ;;
    esac ;;
esac

case "$MODE" in
  web-serve)
    # tmux pane entry: parent run already did update/tools checks.
    network_direct >/dev/null 2>&1 || true
    web_serve_watchdog
    exit $?
    ;;
  status) inside_status; exit 0 ;;
  web-status) web_status_cmd; exit 0 ;;
  web-restart) web_restart_cmd; exit $? ;;
  web-pair) web_pair_cmd; exit $? ;;
  web-logs) web_logs_cmd; exit 0 ;;
  health) inside_health; exit $? ;;
  help) inside_help; exit 0 ;;
  install-tools)
    ensure_tools || exit 1
    exit 0
    ;;
  install-opencode)
    ensure_tools || exit 1
    ensure_opencode 0 || exit 1
    init_project || exit 1
    exit 0
    ;;
  init-project)
    init_project || exit 1
    exit 0
    ;;
esac

# Tools failure must not brick opening: if the binary works, launch
# it (direct-exec fallback covers a missing tmux); only refuse when
# there is nothing working to launch (audit 03 F-09).
if ! ensure_tools; then
  case "$MODE" in
    run|shell|export|web|cli)
      ui_row warn "Tools check failed — continuing anyway"
      ;;
    *)
      ui_error_card "Linux tools install failed" "Check internet, reopen — it resumes from cache."
      fail_pause
      exit 1
      ;;
  esac
fi

case "$MODE" in
  tools)
    ensure_dev_tools || exit 1
    ;;
  export)
    # $1 = dest dir, $2 = stamp (from run.sh export_cmd). This zip
    # is shareable, so project config (.opencode/, opencode.json*)
    # and auth files are excluded: they may carry provider keys
    # (audit 07 M7).
    dest_dir="${1:-/sdcard/Download}"; stamp="${2:-$(date +%Y%m%d-%H%M%S)}"
    case "$stamp" in ''|*[!A-Za-z0-9._-]*) stamp="$(date +%Y%m%d-%H%M%S)" ;; esac
    mkdir -p "$dest_dir" 2>/dev/null || dest_dir="$HOME/opencode-backups"
    mkdir -p "$dest_dir" || { ui_error_card "Cannot create $dest_dir" ""; exit 1; }
    file="$dest_dir/opencodefiles-$stamp.zip"
    if command -v zip >/dev/null 2>&1; then
      tmp_file="$file.tmp.$BASHPID"
      rm -f "$tmp_file" 2>/dev/null || true
      if ( cd "$HOME" && zip -qry "$tmp_file" opencodefiles \
          -x 'opencodefiles/.git/*' '*/node_modules/*' \
             '*/.env' '*/.env.*' '*/*.env' '*/.envrc' '*/.npmrc' \
             '*/.netrc' '*/.pypirc' '*/.git-credentials' \
             '*/.aws/*' '*/.ssh/*' '*/.gnupg/*' '*/.kube/*' \
             '*/.docker/*' '*/*.pem' '*/*.key' '*/*.p12' '*/*.pfx' \
             '*/*.jks' '*/*.keytab' '*/id_rsa*' '*/id_ed25519*' \
             '*/id_ecdsa*' '*/*.ppk' '*/credentials*' \
             '*/*secret*' '*/token.json' '*/tokens.json' \
             '*/htpasswd' '*/.htpasswd' '*/*.keystore' \
             '*/auth.json*' '*/service.json' '*/web-password' 'web-password' '*/web-pair-url' 'web-pair-url' '*/web-repair-request' '*/web.log' '*/opencode.json*' '*/opencode.jsonc*' \
             'opencodefiles/.opencode/*' '*/.opencode/*' ); then
        if mv -f "$tmp_file" "$file"; then
          ui_header "Export complete" "Project zip (secrets excluded)"
          ui_kv "File" "$file"
          ui_kv "Size" "$(mb10_of_bytes "$(stat -c%s "$file" 2>/dev/null || echo 0)") MB"
          printf '\n' 
        else
          rm -f "$tmp_file"; exit 1
        fi
      else
        rm -f "$tmp_file"
        ui_error_card "Export failed" "Check disk space and retry."
        exit 1
      fi
    else
      ui_error_card "zip is not installed yet" "Run opencode-tools or reopen the app, then retry."
      exit 1
    fi
    ;;
  update)
    ui_header "Update" "OpenCode + Debian packages"
    weekly_apt_upgrade
    ensure_opencode 1 || exit 1
    ui_row ok "Now on OpenCode $(installed_version)"
    printf '\n'
    ;;
  shell)
    ensure_opencode 0 || ui_row warn "OpenCode check failed — shell is available to fix it"
    init_project || true
    network_direct
    cd "$PROJECT" || { ui_error_card "Cannot enter $PROJECT" ""; fail_pause; exit 1; }
    shell_help_card
    shopt -s execfail 2>/dev/null || true
    exec /bin/bash -l
    ui_row warn "Could not start /bin/bash — trying /bin/sh"
    exec /bin/sh
    ;;
  run)
    # Fast launch: fresh stamp + markers = skip project/touch/shell
    # config rewrites and JSON/git checks (they re-run every 6h and
    # whenever a marker is missing, so upgrades still apply).
    if [ "$(stamp_age "$STATE/.launch-fast")" -lt 21600 ] && \
       [ -f "$STATE/project-initialized" ] && [ -f "$STATE/tools-installed" ] && \
       [ -f "$STATE/installed" ] && core_tools_ok; then
      :
    else
      init_project || ui_row warn "Project init had problems — continuing"
      atomic_echo "$(date +%s)" "$STATE/.launch-fast" || true
    fi
    if ! ensure_opencode 0; then
      if opencode_bin_ok; then
        ui_row warn "Update check failed — continuing with the working binary"
      else
        ui_error_card "OpenCode install failed" "Check internet, reopen — it resumes from cache."
        fail_pause
        exit 1
      fi
    fi
    network_direct
    if ! cd "$PROJECT"; then
      ui_error_card "Cannot enter $PROJECT" ""
      fail_pause
      exit 1
    fi
    if [ $# -eq 0 ] && command -v tmux >/dev/null 2>&1 && [ -z "${TMUX:-}" ]; then
      ui_hint "Close the app anytime — reopening reattaches this session"
      # Serialize session setup so two launches cannot race creating
      # / killing the session; released before attach.
      _lock_held=0; _lw=0
      while [ "$_lw" -lt 10 ]; do
        if lock_acquire launch-inside; then _lock_held=1; break; fi
        _lw=$((_lw+1)); sleep 1
      done
      if [ "$_lock_held" != "1" ]; then
        # Lock timeout (audit 07 M3): another launch owns session
        # setup. Never do dead-pane surgery or kill/respawn a
        # session we did not verify under the lock -- the second
        # kill could destroy the first launch's fresh live session.
        # Attach to the existing session instead; if none appears
        # shortly, launch OpenCode directly rather than unlocked.
        _waited=0
        while ! tmux has-session -t opencodefiles 2>/dev/null && \
              [ "$_waited" -lt 5 ]; do
          _waited=$((_waited+1)); sleep 1
        done
        if tmux has-session -t opencodefiles 2>/dev/null; then
          ui_hint "Another launch is setting up the session — attaching"
          tmux attach-session -t opencodefiles
          attach_rc=$?
          if [ "$attach_rc" -ne 0 ] && \
             ! tmux has-session -t opencodefiles 2>/dev/null; then
            ui_hint "tmux attach failed — launching OpenCode directly"
            opencode_bin_ok || { ui_error_card "OpenCode binary is not working" "Reopen the app to repair."; fail_pause; exit 1; }
            if [ "$CLI_MODE" = "1" ]; then exec "$BIN" "$@"; else web_serve_watchdog; exit $?; fi
          fi
          exit "$attach_rc"
        fi
        ui_hint "Session setup busy — launching OpenCode directly"
        opencode_bin_ok || { ui_error_card "OpenCode binary is not working" "Reopen the app to repair."; fail_pause; exit 1; }
        if [ "$CLI_MODE" = "1" ]; then exec "$BIN" "$@"; else web_serve_watchdog; exit $?; fi
      fi
      # Heal servers poisoned by v2.2.x remain-on-exit: with it on, an
      # exited pane stays as a dead pane and every reopen attaches to
      # the corpse instead of relaunching OpenCode (audit 03 F-04).
      # The read prompt below already keeps crash output visible.
      tmux set-option -g remain-on-exit off 2>/dev/null || true
      if [ "$CLI_MODE" = "1" ]; then
        _pane_target="$(printf '%q' "$BIN")"
      else
        _pane_target="/bin/bash $(printf '%q' "$STATE/inside.sh") web-serve"
      fi
      pane_cmd="$(printf '%s; rc=$?; printf "%%s %%s\\n" "$rc" "$(date +%%s)" > %q; echo; printf "  \\033[38;2;250;250;250mOpenCode exited (code %%s).\\033[0m Press Enter to close.\\n" "$rc"; read -r _' \
        "$_pane_target" "$STATE/last-opencode-exit")"
      # Upgrade transition: an existing session from the TUI era
      # (or a dead web server) must not be reattached as-is when
      # Web is the default — replace it with the web session.
      if [ "$CLI_MODE" != "1" ] && tmux has-session -t opencodefiles 2>/dev/null; then
        web_password >/dev/null 2>&1 || true
        if ! web_health; then
          tmux kill-session -t opencodefiles 2>/dev/null || true
          ui_hint "Starting OpenCode Web session"
        elif ! grep -q '^gen=' "$STATE/web-ready" 2>/dev/null; then
          # Watchdog from before v2.6.0 (no pair refresh/repair
          # channel): replace the session so the new backend runs.
          tmux kill-session -t opencodefiles 2>/dev/null || true
          ui_hint "Upgrading OpenCode Web backend"
        else
          # Healthy reattach: ask the watchdog for a fresh pair
          # link so this open can always pair, even if the last
          # code was consumed or expired (screenshot-2 root cause).
          atomic_echo "pair" "$STATE/web-repair-request" || true
        fi
      fi
      session_existed=0
      created=0
      if tmux has-session -t opencodefiles 2>/dev/null; then
        session_existed=1
        # Dead-pane recovery: if every pane is dead, kill the session
        # and recreate it below; kill individual dead panes otherwise.
        panes="$(tmux list-panes -t opencodefiles \
                   -F '#{pane_id} #{pane_dead}' 2>/dev/null || true)"
        total=0; dead=0
        for flag in $(printf '%s\n' "$panes" | awk '{print $NF}'); do
          total=$((total+1))
          [ "$flag" = "1" ] && dead=$((dead+1))
        done
        if [ "$total" -gt 0 ] && [ "$dead" -eq "$total" ]; then
          tmux kill-session -t opencodefiles 2>/dev/null || true
          session_existed=0
        elif [ "$dead" -gt 0 ]; then
          printf '%s\n' "$panes" | awk '$NF==1{print $1}' | \
          while read -r dead_pane; do
            [ -n "$dead_pane" ] && \
              tmux kill-pane -t "$dead_pane" 2>/dev/null || true
          done
        elif [ "$total" = "1" ] && prompt_pane="$(read_prompt_pane)"; then
          # Read-prompt trap (audit 07 M4): OpenCode exited cleanly
          # and the pane waits at "Press Enter to close", so a
          # reopen would reattach to the prompt, not OpenCode.
          # read_prompt_pane verified under this lock that no live
          # OpenCode exists; respawn it in place with this launch's
          # locale env (session env is only updated below,
          # after the pane process has already started).
          respawn_cmd="env"
          for v in COLORTERM TERM LANG LC_ALL TZ; do
            if [ -n "${!v:-}" ]; then
              respawn_cmd="$respawn_cmd $v=$(printf '%q' "${!v}")"
            else
              respawn_cmd="$respawn_cmd -u $v"
            fi
          done
          respawn_cmd="$respawn_cmd /bin/bash -c $(printf '%q' "$pane_cmd")"
          if tmux respawn-pane -k -t "$prompt_pane" -c "$PROJECT" \
               "$respawn_cmd" 2>/dev/null; then
            created=1
            session_existed=0
            rm -f "$STATE/last-opencode-exit" 2>/dev/null || true
            ui_hint "OpenCode had exited — relaunched in the existing session"
          fi
          # Respawn failure: fall through and attach to the prompt,
          # exactly the old behaviour; never kill the session here.
        fi
      fi
      if ! tmux has-session -t opencodefiles 2>/dev/null; then
        # No stale-socket rm: tmux unlinks a dead server's socket
        # itself, and rm -rf of the socket dir can orphan a live
        # server after an apt tmux upgrade.
        if tmux new-session -d -s opencodefiles -c "$PROJECT" \
             "/bin/bash -c $(printf '%q' "$pane_cmd")" 2>/dev/null; then
          created=1
        elif tmux has-session -t opencodefiles 2>/dev/null; then
          # Lost a creation race; attach to the winner's session.
          session_existed=1
          panes="$(tmux list-panes -t opencodefiles \
                     -F '#{pane_id} #{pane_dead}' 2>/dev/null || true)"
          if [ "$(printf '%s\n' "$panes" | awk '{print $NF}' | head -1)" = "1" ]; then
            tmux respawn-pane -k -t opencodefiles \
              "/bin/bash -c $(printf '%q' "$pane_cmd")" 2>/dev/null || true
            created=1
            session_existed=0
          fi
        fi
      fi
      if [ "$created" = "0" ] && [ "$session_existed" = "0" ] && \
         ! tmux has-session -t opencodefiles 2>/dev/null; then
        lock_release launch-inside
        ui_hint "Could not create tmux session — launching directly"
        opencode_bin_ok || { ui_error_card "OpenCode binary is not working" "Reopen the app to repair."; fail_pause; exit 1; }
        if [ "$CLI_MODE" = "1" ]; then exec "$BIN" "$@"; else web_serve_watchdog; exit $?; fi
      fi
      # Options/environment AFTER the session exists (setting them on
      # a nonexistent server silently did nothing on first launch),
      # scoped to our session, not the user's global tmux.
      tmux set-option -t opencodefiles remain-on-exit off 2>/dev/null || true
      tmux set-option -t opencodefiles status-interval 15 2>/dev/null || true
      tmux set-option -t opencodefiles history-limit 100000 2>/dev/null || true
      # Touch: forward taps/scroll as mouse events to OpenCode.
      # Applied on every launch so a session created before this
      # upgrade gains mouse without being recreated.
      tmux set-option -t opencodefiles mouse on 2>/dev/null || true
      # Clean any proxy vars an older version left in the session env.
      for v in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy \
               ALL_PROXY no_proxy NO_PROXY; do
        tmux set-environment -t opencodefiles -u "$v" 2>/dev/null || true
      done
      for v in COLORTERM TERM LANG LC_ALL TZ; do
        if [ -n "${!v:-}" ]; then
          tmux set-environment -t opencodefiles "$v" "${!v}" 2>/dev/null || true
        else
          tmux set-environment -t opencodefiles -u "$v" 2>/dev/null || true
        fi
      done
      tmux pipe-pane -t opencodefiles \
        "cat >> $(printf '%q' "$HOME/session-history.log")" 2>/dev/null || true
      lock_release launch-inside
      tmux attach-session -t opencodefiles
      attach_rc=$?
      if [ "$attach_rc" -ne 0 ] && \
         ! tmux has-session -t opencodefiles 2>/dev/null; then
        # Attach failed and no session survives: fall back to a
        # direct launch instead of flash-closing the app.
        ui_hint "tmux attach failed — launching OpenCode directly"
        opencode_bin_ok || { ui_error_card "OpenCode binary is not working" "Reopen the app to repair."; fail_pause; exit 1; }
        if [ "$CLI_MODE" = "1" ]; then exec "$BIN" "$@"; else web_serve_watchdog; exit $?; fi
      fi
      exit "$attach_rc"
    fi
    # Args mode / no tmux: verify before exec, never exec a corpse.
    if ! opencode_bin_ok; then
      ui_error_card "OpenCode binary is not working" "Reopen the app to repair it."
      fail_pause
      exit 1
    fi
    if [ "$CLI_MODE" = "1" ]; then
      exec "$BIN" "$@"
    else
      web_serve_watchdog
      exit $?
    fi
    ;;
  *)
    ui_error_card "Unknown mode '$MODE'" \
      "Modes: run(web) cli shell status health help version tools export update"
    fail_pause
    exit 1
    ;;
esac
