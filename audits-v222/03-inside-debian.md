# Audit 03 — inside.sh + Debian/OpenCode/Tor runtime (v2.2.2 fix)

Scope: `termux-app/app/src/main/assets/opencode/inside.sh` (539 lines, runs in Debian
bookworm arm64 via proot) cross-checked against `run.sh` (2179 lines, host/Termux),
compared with v2.1.0 scripts extracted from
`~/workspace/your_files/OpenCode-CLI-v2.1.0-arm64.apk` (`assets/opencode/`).
Read-only audit; simulations in `/tmp` only. `bash -n` passes on both scripts.
Labels: **PROVEN** = reproduced by simulation or unambiguous code logic;
**RISK** = plausible on-device, needs device confirmation.

## Headline findings (fix these first)

1. **CRITICAL / PROVEN — Tor proxy is NEVER applied in v2.2.x.** The new
   `apply_proxy` validator regex (`inside.sh:416`) rejects every line of the
   `proxy.env` that `run.sh:1140-1149` generates, because `\[\]` inside a GNU
   grep ERE bracket expression closes the class early. Every launch prints
   `Network: proxy config invalid; direct connection` and OpenCode runs with
   the user's real IP (or fails outright on a filtered network). Regression
   vs v2.1.0 (no validator). Reproduced with the exact pattern extracted from
   the file and with a stubbed full `inside.sh run`.
2. **CRITICAL / PROVEN — Dead tmux pane trap: after quitting OpenCode once,
   the app can never reopen it.** `remain-on-exit on` (`inside.sh:526`) is set
   globally on the second launch (first launch it silently fails: no server
   yet). When OpenCode then exits and the user presses Enter at the prompt,
   the pane stays as a dead pane, the session persists, and every later
   launch does `has-session` → true → `attach-session` to the dead pane.
   OpenCode is never recreated. Reproduced with real tmux 3.4 using the exact
   command order from `inside.sh:516-534`. Regression vs v2.1.0
   (`new-session -A`, no remain-on-exit, no read prompt).
3. **HIGH / PROVEN (logic) — Marker trust: a wiped/replaced Debian rootfs is
   never repaired.** Tools markers live in shared `$HOME/.opencode-apk`, the
   tools live in the rootfs. If the rootfs is removed/reinstalled
   (`run.sh:794-799`) or restored from a mismatched vault snapshot, markers
   survive, `ensure_tools` skips apt forever, and curl/git/tmux/python may
   simply not exist. No core-command verification anywhere.
4. **HIGH / PROVEN (logic) — Auto-update failure can leave a broken binary
   and still report success.** `inside.sh:401-403` swallows
   `install_opencode` failure; if rollback also failed, `ensure_opencode`
   returns 0, touches `installed`, and the script execs the broken binary.
5. **HIGH / PROVEN — Valid JSONC config with an inline comment is judged
   corrupt and reverted.** The validator (`inside.sh:197-209`) only strips
   full-line `//` comments. `{"model":"x" // pick\n}` → quarantined +
   restored to backup/default on every launch; user config edits silently lost.

---

## Path / state cross-check (host HOME vs Debian /root)

Design assumption, verified against proot-distro docs: `--shared-home`
(v5, was `--termux-home` in v4) binds Termux `$HOME` over the guest user's
home, i.e. `/root` inside == `/data/data/com.termux/files/home` on host.
`run.sh:1949-1951` also passes `--shared-tmp` (host `$PREFIX/tmp` == guest
`/tmp`) and `--work-dir /root/opencodefiles`, and invokes
`/bin/bash /root/.opencode-apk/inside.sh`. Java copies both scripts into host
`$STATE` (`OpenCodeSetup.java:44-45`). Under that bind, these coincide and are
**correct**:

| File | run.sh | inside.sh | Verdict |
|---|---|---|---|
| `config.env` | writes/parses `$STATE/config.env` (122,167) | reads `UPDATE_CHECK` only (39-42) | OK, but see F-14 |
| `proxy.env` | writes (1140), deletes when Tor dead (1863,2124,2130) | reads/sources (413-426) | Path OK, content rejected (F-01) |
| `last-exit-ip` | writes (1139,1384) | reads for banner (427) | OK |
| `installed` | reads/touches (704,711,729,1924,1983) | touches (382,408) | OK, semantics F-17 |
| `tools-installed` | touches on vault restore (711), reads (711) | writes (114), reads (100,451) | OK path, trust bug F-03 |
| `last-opencode-exit` | reads+deletes in crash guard (2141-2144) | pane shell writes (529) | OK, races F-07 |
| `.lock-*` | same dir, pid_is run.sh/inside.sh (67-101) | same (48-70) | OK, PID space shared (proot does not fake PIDs) |
| `opencodefiles/` project | `$HOME/opencodefiles` (30) | `/root/opencodefiles` (15) | Same dir via bind |
| `~/.opencode/bin/opencode` | — (vault includes `home/.opencode`) | installs/runs (305-351,537) | Shared; survives rootfs wipe (good) |
| `~/.config/opencode/`, `~/.local/share/opencode/` (auth) | — | config protect (232-234); auth untouched | Shared; auth unprotected F-16 |
| `session-history.log` | rotate/search (1768,1793) | pipe-pane appends (533) | OK |
| inside-only state | — | `latest-version-cache`, `opencode-version-cache`, `tools-v2/v3-installed`, `tools-topup-attempt`, `last-apt-upgrade`, `dev-tools-installed`, `opencode-prev/`, `opencode-installer.sh`, `installer-hashes.log`, `opencode.json.bak`, `global-opencode.json.bak` | All in shared STATE; vault snapshot includes them (except `opencode-prev`, excluded run.sh:531) |

Mismatches / split-brain risks:

- **F-03a (RISK, high impact): everything above depends on the shared-home
  bind actually landing on `/root`.** There is no self-check and no fallback.
  If a proot-distro version binds host home at its original path instead, or
  the flag is dropped/renamed, `/root/.opencode-apk/inside.sh` does not exist
  → bash exits 127 → `login_debian_retry` does not retry (rc≥126,
  run.sh:1956) → app flash-closes. Same for `--work-dir /root/opencodefiles`
  if the project dir is absent in the rootfs view. Patch (run.sh
  `login_debian`): add an explicit bind so semantics don't depend on the flag
  name, e.g. `--bind "$HOME:/root"` (accepting the overlap warning), and/or a
  preflight `[ -f "$STATE/inside.sh" ]` + doctor line printing
  `login_debian` probe of `/root/.opencode-apk/inside.sh` existence.
- **Vault excludes point at the wrong tree (PROVEN, minor):**
  `run.sh:534,537` exclude `rootfs/root/.npm` and `rootfs/root/.cache`, but
  with shared home npm cache is `home/.npm` (not excluded → snapshot bloat)
  and cache is `home/.cache` (excluded at 517, so 537 is dead).
  `last-opencode-exit`, `tools-topup-attempt`, `latest-version-cache` are
  snapshotted and resurrected on restore (stale crash record counts toward
  the crash guard; stale backoff/throttle carry over).
- **`OPENCODE_INSIDE_HOME` (inside.sh:8) is dead code in production**: proot
  strips host env; nothing passes `--env`. Only useful for tests. Harmless.
- **Env is stripped at the proot boundary** (proot-distro builds a clean
  guest env: HOME/USER/TERM/COLORTERM + image Env). Consequences inside.sh
  does not compensate for: `LANG`/`LC_ALL` unset (C/POSIX locale — Persian/
  unicode TUI rendering, python encoding), `TZ` unset (guest `/etc/localtime`
  = UTC; git commits, logs, OpenCode timestamps not Asia/Tehran),
  `COLORTERM` only if host set it and tmux does not propagate it into panes
  (not in tmux `update-environment`, not in the set-environment loop).
  Patch at top of inside.sh:
  ```bash
  export LANG="${LANG:-C.UTF-8}" LC_ALL="${LC_ALL:-C.UTF-8}"
  [ -n "${TZ:-}" ] || export TZ="$(cat "$STATE/timezone" 2>/dev/null || echo UTC)"
  ```
  with run.sh writing `$STATE/timezone` from `getprop persist.sys.timezone`,
  and add `COLORTERM TERM` to the tmux set-environment loop (517) with
  `COLORTERM=truecolor` default when TERM is `*256color`.

---

## Findings

### F-01 CRITICAL/PROVEN — proxy validator rejects generated proxy.env; Tor never used
- Where: `inside.sh:416-420`; generator `run.sh:1140-1149`.
- Trigger: every launch with Tor up. Pattern
  `'^(export )?[A-Za-z_]+="?[A-Za-z0-9.:/_@%,\[\]-]+"?$'` — in GNU grep ERE,
  `\]` inside `[...]` is a literal backslash followed by the closing `]`, so
  the class ends at `...%,\[` and the pattern then demands literal `\]-`
  after the value. No normal line matches. Verified: exact pattern extracted
  from file → both generated lines reported non-matching; stubbed
  `inside.sh run` printed `proxy config invalid; direct connection` and the
  stub OpenCode/tmux saw empty `http_proxy`.
- Symptom: Tor starts, exit IP verified host-side, banner claims new IP, but
  OpenCode traffic is direct (real IP leak; on filtered networks model APIs
  unreachable → "app broken"). Also `tmux set-environment -g -u http_proxy…`
  actively unsets proxy in the tmux global env.
- Patch (whitelist, don't just fix the class — see F-02):
  ```bash
  apply_proxy() {
    local f="$STATE/proxy.env" line k v ok=1
    # parse, never source: only the 8 known vars, only loopback Tor ports
    if [ -f "$f" ]; then
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          'export http_proxy="http://127.0.0.1:9080"'|\
          'export https_proxy="http://127.0.0.1:9080"'|\
          'export HTTP_PROXY="http://127.0.0.1:9080"'|\
          'export HTTPS_PROXY="http://127.0.0.1:9080"'|\
          'export all_proxy="socks5h://127.0.0.1:9050"'|\
          'export ALL_PROXY="socks5h://127.0.0.1:9050"'|\
          'export no_proxy="localhost,127.0.0.1"'|\
          'export NO_PROXY="localhost,127.0.0.1"') ;;
          *) ok=0 ;;
        esac
      done < "$f"
      if [ "$ok" = 1 ] && grep -q '^export https_proxy=' "$f"; then
        if timeout 3 bash -c 'exec 3<>/dev/tcp/127.0.0.1/9080' 2>/dev/null; then
          . "$f"; echo "Network: Tor exit IP …"; return 0
        fi
        echo "Network: Tor proxy not responding; direct connection"; return 0
      fi
      echo "Network: proxy config invalid; direct connection"; return 0
    fi
    echo "Network: direct connection"
  }
  ```
  Minimal one-char-class fix if whitelist is rejected:
  `'^(export )?[A-Za-z_]+="?[][A-Za-z0-9.:/_@%,-]+"?$'` (verified: generated
  file then passes). Add a unit test feeding the exact run.sh heredoc output
  through the validator — current tests only grep for strings.

### F-02 HIGH/PROVEN — proxy.env validation is not a whitelist; empty file = false Tor claim
- Where: `inside.sh:412-431`.
- Even with F-01 fixed: any `export NAME=value` with the allowed charset is
  sourced — `LD_PRELOAD`, `PATH`, `BASH_ENV`, or a proxy pointing at an
  arbitrary host all pass (charset allows `/ . :`); liveness check hardcodes
  port 9080 regardless of file contents. Empty `proxy.env` passes validation
  (no non-matching lines), sources as no-op, and prints
  `Network: Tor exit IP …` while direct. Comment-only file is "invalid"
  (safe direction). TCP-connect to 9080 also passes if any other process
  (Orbot, another app) listens there, and passes when Tor accepts TCP but
  circuits are dead → OpenCode requests hang with no fallback.
- Patch: whitelist parser in F-01 (exact lines, require https_proxy line).
  Optionally verify the tunnel with a real request before claiming Tor:
  `timeout 8 curl -fsS -x http://127.0.0.1:9080 https://check.torproject.org/api/ip`
  — but that adds launch latency; at minimum keep the banner honest.
- Fail-closed gap: inside.sh never reads `TOR_FAIL_CLOSED`. If Tor dies
  between host `setup_new_ip` success and `apply_proxy`, inside falls back
  to direct even with `TOR_FAIL_CLOSED=1` (host check at run.sh:2108-2115
  already passed). Patch: parse `TOR_FAIL_CLOSED` from config.env like
  `UPDATE_CHECK` (39-42) and `exit 1` with message instead of direct
  fallback when set and proxy.env existed but Tor is dead/invalid.

### F-03 HIGH/PROVEN(logic) — tools markers trusted blindly; rootfs wipe = permanent breakage
- Where: `inside.sh:100,114,116-146,450-458`; host rootfs removal
  `run.sh:794-799`; vault restore touches markers `run.sh:711`.
- Trigger: Debian rootfs deleted/reinstalled (partial-install cleanup,
  manual `proot-distro remove`, vault restore onto fresh rootfs, apt purge,
  dpkg corruption). Markers in shared home survive → `ensure_tools` skips
  stage installs; only the v3 top-up verifies its five commands. Missing
  curl → installer download fails 3× → rollback/none → exit 1 loop. Missing
  tmux → silent direct-exec fallback. Missing git/rg/python → OpenCode
  degraded, config protection off. `/etc/profile.d/opencode.sh` (112) also
  only written on first-ever run; same for resolv.conf repair assumptions.
- Patch: cheap verification every launch, self-heal by clearing marker:
  ```bash
  core_tools_ok() { local c; for c in curl git tmux tar python3 rg unzip; do
    command -v "$c" >/dev/null 2>&1 || return 1; done; }
  # in ensure_tools, before marker check:
  if [ -f "$STATE/tools-installed" ] && ! core_tools_ok; then
    echo "(Debian tools missing despite marker; reinstalling...)"
    rm -f "$STATE/tools-installed" "$STATE/tools-v2-installed" "$STATE/tools-v3-installed"
  fi
  ```
  Same for `dev-tools-installed` (check `gcc`/`pip3`) or drop that marker's
  authority. Also rewrite `/etc/profile.d/opencode.sh` whenever missing.

### F-04 CRITICAL/PROVEN — tmux remain-on-exit dead-pane trap + options applied in wrong order
- Where: `inside.sh:509-534`. Reproduced with tmux 3.4, exact order:
  1. Fresh launch: `tmux start-server` exits immediately (no sessions,
     `exit-empty on`), so the whole `set-environment` loop (517-523) and
     `set-option -g remain-on-exit on` (526) fail silently (`|| true`).
     First pane still gets proxy env by client inheritance (once F-01 is
     fixed), but tmux global env is never set on first launch.
  2. Reopen while session alive: server exists → remain-on-exit now applies
     to the existing window.
  3. OpenCode exits → read prompt → Enter → bash exits → pane remains dead
     (`pane_dead=1`), session persists.
  4. Every later launch: `has-session` true → no new session → attach to
     dead pane. OpenCode never opens again; no in-app recovery (user would
     need `tmux kill-server` inside Debian, which they cannot reach because
     the app only attaches).
- Symptom matches "won't open / closes / stuck" after first quit or crash.
- Patch (simplest correct): delete remain-on-exit (the `read` prompt already
  keeps crash output visible), create session before setting options, and
  respawn dead panes:
  ```bash
  if tmux has-session -t opencodefiles 2>/dev/null; then
    if [ "$(tmux list-panes -t opencodefiles -F '#{pane_dead}' 2>/dev/null | head -1)" = "1" ]; then
      tmux kill-session -t opencodefiles 2>/dev/null || true
    fi
  fi
  if ! tmux has-session -t opencodefiles 2>/dev/null; then
    tmux new-session -d -s opencodefiles -c "$PROJECT" "<pane command>" || {
      echo "ERROR: could not create tmux session"; sleep 5; exit 1; }
  fi
  tmux set-option -t opencodefiles status-interval 15 2>/dev/null || true
  # history-limit is per-window and not retroactive; set via new-session -x/-y
  # or accept default for first pane. Do not set -g (hijacks user's own tmux).
  ```
  Also: `new-session … || true` (529) then `exec attach` (534) — if creation
  failed, attach exits instantly with "no sessions", flash-close, and host
  retries the whole launch once (run.sh:1953-1961). Fail loudly with sleep.
- Related: existing pane keeps its original proxy env forever. Global
  `set-environment` does not affect the running OpenCode. Pane created
  direct (Tor failed) stays direct on later Tor launches (IP leak); pane
  created with Tor stays proxied in `direct` mode / after Tor death (all
  requests fail, looks broken). At minimum document; better: record pane
  proxy mode in STATE at creation and warn/recreate when it differs from the
  current launch mode. Recreating kills the session — needs user-visible
  choice, so warn + `opencode-direct` semantics fix is a product decision.
- `pipe-pane` (533) without `-o` replaces the pipe each launch (fine), but
  runs against dead panes too (silently fails) and the log path is unquoted
  (`cat >> $HOME/session-history.log`) — breaks if HOME ever contains spaces.
  Quote it: `"cat >> \"$HOME/session-history.log\""`. History log growth is
  handled host-side (rotate at 50MB, run.sh:1798) — OK.
- Stale-socket cleanup (513-515): `tmux ls` fails for reasons other than a
  dead server (protocol mismatch after apt upgrades tmux under a running
  server; permission error; race with a concurrent launch between
  start-server and new-session). `rm -rf /tmp/tmux-$(id -u)` then orphans the
  live server+OpenCode and can delete a socket another launch just created.
  Patch: only remove when the socket file exists and a connect fails, and
  serialize launches with the existing lock (`lock_acquire launch-inside`
  around 513-534), or drop the rm entirely — tmux itself handles stale
  sockets by unlinking on server start in most cases.

### F-05 HIGH/PROVEN(logic) — auto-update branch swallows install+rollback failure
- Where: `inside.sh:398-409`.
- `install_opencode` returns 1 only when install failed AND rollback failed/
  absent (348). Auto-update branch ignores it, `rc` stays 0, `installed`
  touched, broken binary exec'd → instant crash in pane, crash-loop guard
  eventually reinstalls. Patch:
  ```bash
  if ! install_opencode; then
    if opencode_bin_ok; then echo "(Update failed; continuing with $cur.)"
    else echo "ERROR: OpenCode update broke the install and rollback failed."; rc=1; fi
  fi
  ```

### F-06 HIGH/PROVEN — JSONC validator false-corrupt on inline comments; config reverted
- Where: `inside.sh:197-237`. Reproduced exact regexes in Python:
  inline comment → invalid; `//` inside strings at line start and `/* */`
  inside strings can also flip verdicts both ways.
- Trigger: user (or OpenCode itself) writes `opencode.json` /
  `~/.config/opencode/opencode.json` with trailing `// comment`, a legal
  JSONC form. Every launch: file quarantined to `.bad-<ts>`, restored from
  backup (which is overwritten with the last valid version each launch,
  214-215, so a syntactically-valid-but-semantically-bad config also becomes
  the backup), user edits lost, message says "config was corrupt".
- Patch: proper JSONC stripper that respects strings (small state machine in
  the embedded Python: iterate chars, track in-string/escape, drop `//…\n`
  and `/*…*/` only outside strings, then trailing-comma pass outside
  strings), or use `python3 -c` with a vendored minimal parser. Also protect
  `opencode.jsonc` variants if OpenCode v2 reads them, and respect
  `XDG_CONFIG_HOME` if set in guest env instead of hardcoding `~/.config`.
- Minor in same block: quarantine prune `ls -t "$1".bad-* | while read`
  breaks on spaces/newlines in filenames; `.bad` timestamp is second-
  granularity (same-second collisions overwrite); `protect_json_config`
  silently skips when python3 missing (marker-trust scenario F-03) and when
  the config path is a directory (`[ -f ]` false) — OpenCode then crashes on
  it with no repair. README/AGENTS/opencode.json deleted by user are
  recreated every launch (159-191); `.gitignore` append merges with a
  missing trailing newline (proven: `node_modules` + `.env` →
  `node_modules.env`), and `touch .gitignore` every launch defeats the
  host project-sync change check (run.sh:628-632).

### F-07 MEDIUM/PROVEN(logic) — exit-path and crash-record races
- `cd "$PROJECT" || exit 1` (508), tmux attach failure (534), direct
  `exec opencode "$@"` failure (537): no message, no sleep → flash-close.
  Other failure paths sleep 5 (455,503). Make all terminal failures print
  reason + `sleep 5` (or wait for Enter when stdin is a tty).
- `last-opencode-exit` is written when OpenCode exits, before the Enter
  prompt (529). If user detaches at the prompt, host crash guard consumes
  and deletes it (run.sh:2141-2144) while the pane still waits; combined
  with F-04 the record/session state diverge. Direct-args mode (537) writes
  no record at all → crash guard blind.
- Unknown MODE falls into `run|*` (499): a typo'd host mode launches
  OpenCode instead of erroring. `init-project`/`install-opencode` exit 0
  even when `init_project` fails (441-446). `version` mode prints
  "OpenCode x is up to date" before the version (405,463) — host
  `doctor` `head -1` (run.sh:1909) shows the wrong line.
- `export` (480): `zip && mv && ls || { rm; exit 1; }` — if `ls` fails after
  successful mv, export reports failure. Stamp collisions overwrite.
  Export while OpenCode/git mutate the tree can make zip return non-zero
  and delete the tmp with no partial result.

### F-08 HIGH/RISK — installer contract: no arch/glibc preflight, reinstall loops, disk math
- Where: `inside.sh:256-410`. Official installer (fetched
  https://opencode.ai/v2/install, 2026-12-22): detects `uname -m`
  (aarch64→arm64), musl via `/etc/alpine-release`/`ldd`, installs
  `@opencode/cli-linux-arm64` tarball from npm registry to
  `$HOME/.opencode/bin`, `mv` over existing binary, adds `opencode2` shim.
  Debian bookworm glibc 2.36 ≥ OpenCode's 2.31 floor — OK today.
- No preflight in inside.sh: wrong-arch rootfs (armhf/x86 vault/manual
  extract; host `debian_ok` run.sh:772-782 only checks `/bin/bash` +
  `debian_version`) → uname still says aarch64 → arm64 binary downloaded →
  loader missing → `opencode_bin_ok` false → full reinstall every launch,
  forever, with no diagnostic. Patch before install:
  ```bash
  [ "$(dpkg --print-architecture 2>/dev/null)" = "arm64" ] || {
    echo "ERROR: Debian rootfs arch is $(dpkg --print-architecture), need arm64. Run opencode-repair."; return 1; }
  ```
  And surface the real `--version` stderr once on failure instead of
  discarding it (301, 265): capture to `$STATE/last-bin-error.log`.
- `opencode_bin_ok` (298-303): size >1MB + `timeout 20 --version`. On a cold
  proot/Bun start under memory pressure 20s can expire → treated as broken →
  260MB reinstall → worse pressure. It is exec'd repeatedly per launch
  (357/363/385/390, install prev-check 311, verify 337). Cache the OK verdict
  keyed like `installed_version` (size+mtime+inode) for the launch, and
  raise first-probe timeout. `installed_version` cache key is size+mtime
  seconds (259): same-size same-second replacement returns stale version
  (minor; add inode `stat -c '%s-%Y-%i'`).
- Version parse (265): `awk '{print $NF}'` per line — multi-line
  `--version` output (update notices) makes `cur` multi-line and the
  `sort -V` comparison (399) garbage. Take `head -1` first. `sort -V`
  verified: prerelease `2.7.0-beta.1` > `2.6.3`, so a beta latest would
  auto-install; endpoint currently returns stable `2.6.7` (fetched), format
  `{"version":"2.6.7",…}` matches the sed (289) — OK.
- Disk: binary ~260MB; prev copy another ~260MB kept forever in STATE
  (`opencode-prev`, only vault-excluded, `clean` doesn't remove it);
  installer tmp tarball+extract in `${TMPDIR:-/tmp}` = shared host tmp.
  Disk guard skips update only below 500MB free (379) — with 600MB free:
  prev copy 260 + download/extract ~350 → fails mid-install, rollback path.
  Raise guard to ~900MB when prev copy will be made, or hardlink prev
  (`cp -al` same filesystem, instant, no space; installer `mv` replaces
  inode so hardlink keeps old binary intact — verify mv-over-hardlink
  semantics: rename replaces directory entry, linked inode preserved. Yes.)
- Installer has no download timeouts of its own (metadata curl, package
  curl); inside wraps with `timeout 600` and `retry` ×3 → worst case ~30min
  "frozen" launch on a hung connection, and `check_version` in the installer
  runs the old binary `--version` with no timeout. Reduce to
  `timeout 240` + retry only on download-stage failure, print progress note.
  Also pin env for installer: `VERSION= NPM_CONFIG_REGISTRY= SHELL=/bin/bash`
  (bash sets SHELL itself — verified `env -i bash -c` → `/bin/bash` — so
  SHELL is not a bug; VERSION/registry leak only if guest image Env sets
  them, cheap to pin). `curl` reads shared `~/.curlrc` — add `-q` to all
  curl calls (288,321) so a host curlrc can't inject proxy/options.
- `latest_version` throttle (273-296): future-dated cache (clock skew, vault
  restore) suppresses update checks until then+6h; same pattern in
  tools-topup backoff (132) and weekly apt (241-254). Clamp:
  `[ "$last" -gt "$now" ] && last=0` in all three.

### F-09 MEDIUM/PROVEN(logic) — apt/dpkg concurrency and hangs
- `APT_OPTS` (72-77) lacks `-o DPkg::Lock::Timeout=…`: background tools
  top-up (137-143, up to ~240s) vs foreground `tools`/`update`/weekly
  upgrade vs a second launch's first-run apt → immediate "Could not get
  lock" failure, `retry` 3×5s may not outlast it. First-run `ensure_tools`
  has **no lock at all** — double launch during first install races apt.
  Patch: add `-o DPkg::Lock::Timeout=180` to APT_OPTS and
  `lock_acquire tools-install` around the stage installs (wait like
  ensure_opencode does, or exit with "setup already running").
- No timeout on first-run/weekly/dev apt (103-109,152-154,248): hung mirror
  = frozen screen (Acquire timeouts are per-file). Wrap
  `timeout 900 apt-get …` for stages, `timeout 600` weekly; on weekly
  failure stamp is not updated → every `update` re-runs the full upgrade
  before touching OpenCode. Stamp attempt + backoff like tools-topup.
- `repair_dpkg` (89-96) runs on **every** inside invocation including
  version probes and export: `dpkg --audit` + possible
  `dpkg --configure -a`/`apt install -f` with no timeout and no lock —
  can mutate the system during a read-only probe and race the background
  top-up. Gate it: only when audit output non-empty (already) **and** mode
  is install/run/update/tools; add `timeout 300`.
- Background top-up: attempt stamp written before trying (135) → signal-9 /
  proot exit kills orphan apt mid-dpkg, yet 24h backoff applies; zip stays
  missing → export fails for a day. Orphan also races vault snapshot
  (tar of rootfs mid-apt → inconsistent snapshot) and weekly upgrade.
  Patch: stamp only on completed failure, or shorten backoff to 1h; take
  `lock_acquire apt` in top-up and check it in snapshot path host-side.
  Top-up marker touched if commands exist even if dpkg left them
  unpacked-unconfigured (120-123).
- `ensure_tools` failure semantics (450-458): with marker present it
  virtually never returns non-zero (repair_dpkg/top-up swallow errors), so
  "continuing anyway" is dead code; without marker, failure exits 1 for
  **all** modes including `shell`/`version`/`export` — user can't get a
  shell to fix things. Allow `shell` to proceed with a warning.

### F-10 MEDIUM/PROVEN(logic) — `version` probe is not a probe
- `version` mode (461-464) runs full `ensure_tools` + `ensure_opencode 0`:
  may apt-repair, spawn background apt, check network (12s), download and
  install an update, wait up to 300s on the update lock (360-368), touch
  `installed`. Host calls it as a health check in at least five places
  (run.sh:710,728,1908-1909 twice,1923,1983,2165), including on every launch
  when `installed` is missing (1983) and inside crash-loop repair. A slow/
  offline update turns "check" into minutes of hang or a spurious failure
  that triggers reinstall (1912,2165). Patch: add `version --probe` path in
  inside.sh that only runs `opencode_bin_ok` + `--version` with short
  timeout and no mutation; host probes use it; explicit `version` command
  keeps self-heal behavior.

### F-11 MEDIUM/RISK — DNS repair only when nameserver absent
- `inside.sh:20-22` (+ host twin run.sh:1870-1877): if resolv.conf contains
  any IPv4 nameserver — dead, unreachable, Android stub — it is never
  repaired; glibc resolver then fails every apt/curl with cryptic errors.
  If resolv.conf is a dangling symlink (systemd-resolved style in some
  rootfs), the `printf >` fails silently (`|| true`) forever. IPv6-only
  nameserver triggers overwrite with IPv4 (breaks v6-only networks).
  Patch: test resolution (`getent hosts deb.debian.org` with timeout) and
  rewrite when it fails; `rm -f` symlink before writing; keep existing
  nameservers as first entries, append fallbacks. Note 8.8.8.8/1.1.1.1 may
  be filtered on the user's network — Tor path doesn't help apt/installs,
  which are deliberately direct (line 12 unsets proxy; also unset
  `no_proxy/NO_PROXY` there — currently leaked guest env can set
  `no_proxy=*` and bypass Tor even after F-01 fix).

### F-12 MEDIUM/RISK — git identity / safe.directory inside Debian
- `init_project` git-inits (238-240) but never sets identity or
  safe.directory. Host auto-commit sets local config (run.sh:1532-1536), but
  commits made by OpenCode/user inside Debian fail with "unable to
  auto-detect email" if shared `~/.gitconfig` has none, and git may refuse
  with "dubious ownership" (fake-root uid 0 vs real app uid ownership
  mapping under proot). Patch in init_project:
  ```bash
  git config --global --add safe.directory "$PROJECT" 2>/dev/null || true
  git config --global user.name  >/dev/null 2>&1 || git config --global user.name  "OpenCode CLI"
  git config --global user.email >/dev/null 2>&1 || git config --global user.email "opencode@localhost"
  ```
  (writes shared `~/.gitconfig` — also fixes host side.)

### F-13 LOW-MEDIUM — terminal/TUI environment
- TERM fix (507) only in run mode, after apply_proxy; shell/version/update
  unprotected. `infocmp` may not exist (ncurses-bin not in tool list) →
  TERM forced to xterm-256color always (acceptable fallback, but then a
  valid `tmux-256color` is downgraded). Pane TERM comes from tmux
  `default-terminal`, not the exported TERM — set
  `tmux set-option -g default-terminal "tmux-256color"` (with fallback if
  terminfo missing) and propagate COLORTERM (see env section). No
  `TERMINFO` issues expected in Debian base. Window size: attach from a
  second client shrinks to smallest client — standard tmux, note only.

### F-14 LOW/PROVEN — config.env parsing inside is narrower than host
- `inside.sh:39-42`: `grep '^UPDATE_CHECK='` misses leading whitespace and
  CRLF (`UPDATE_CHECK=0\r` rejected → stays 1), both accepted by host
  `config_valid`/`parse_config` (run.sh:138-153). Proven by simulation.
  User disables update checks, inside keeps checking. Patch:
  `grep -E '^[[:space:]]*UPDATE_CHECK=' … | tr -d '\r' | cut -d= -f2`.
  Same helper should read `TOR_FAIL_CLOSED` (F-02).

### F-15 LOW — locks
- `lock_acquire` (48-64): pid-file write failure is ignored → owner unknown
  → lock stealable after 5s while owner alive (disk-full scenario) →
  concurrent installs. `pid_is` substring match: any process with
  `inside.sh`/`run.sh` in cmdline (editor, grep) counts as owner. Waiter
  cap 300s (360) < worst-case updater 3×600s → waiter exits 1 "reopen in a
  minute" during legitimate long update; and if binary is OK the waiter
  returns immediately and attaches while binary is being replaced (safe due
  to mv, but version banner may lie). Lock not released on SIGKILL — handled
  by pid-dead steal, OK. `lock_release` correct (owner-only).

### F-16 LOW-MEDIUM/RISK — auth/data dirs unprotected; concurrent OpenCode
- `~/.local/share/opencode/auth.json` (shared home) is never validated;
  corrupt auth → OpenCode login crash loop with no quarantine/repair, unlike
  config. Add same JSON protect (backup in STATE) — careful: backup of auth
  in STATE is then vault-snapshotted to /sdcard; it already is via home.
  Direct-args mode can start a second OpenCode against the same data dir
  while the tmux one runs (sqlite/lock contention). Warn if tmux session
  exists and args mode is used.
- Inside errors are terminal-only; normal-launch failures leave no log
  (host backend.log doesn't capture inside output except first-install UI).
  Tee key failures to `$STATE/inside-last-error.log` for doctor.

### F-17 LOW — marker semantics
- `installed` touched on disk-guard skip (382), bin-OK-version-unknown
  (390-391 via rc=0), and any ensure success — host gates installer UI and
  storage dialogs on it. Acceptable, but combined with F-03 it can assert
  "installed" for a rootfs with no tools. Tie touching `installed` to
  `core_tools_ok` + `opencode_bin_ok`.

## Regressions vs v2.1.0 (inside.sh 391 → 539 lines)

Introduced in v2.2.x: F-01 proxy validator (Tor broken), F-04 remain-on-exit
+ read prompt + has-session logic (dead-pane trap; v2.1 `new-session -A`
recreated cleanly), background tools top-up with pre-stamp backoff (F-09),
version/latest caches (stale/future-timestamp edges F-08), JSONC validator
(fixes v2.1 plain-JSON reverting commented configs, but inline comments
still false-corrupt F-06), lock wait 30→150 iterations (longer hang),
download-then-execute installer (good; hash log unbounded, never rotated).
Fixed since v2.1 and verified good: dpkg lock files no longer deleted,
lock steal via atomic rename + pid identity, atomic state writes, global
config protection, tools-failure continue-anyway intent, TERM fallback,
export secret patterns, update-check throttle intent, rollback on broken
update (except F-05 branch).

## Checked OK
- `bash -n` both scripts; `set -u` without `-e` is deliberate and mostly
  handled (`${var:-}` guards; `"$@"` safe on bash ≥4.4; indirect `${!v:-}`
  safe). Ctrl-C during retry: bash exits (pty simulation) — not a bug.
- Installer URL/flags current (`/v2/install --no-modify-path`), arch/musl
  detection upstream, install dir matches inside.sh expectations,
  `opencode --version` format `opencode vX.Y.Z` parses correctly,
  latest-version endpoint format matches parser, bookworm glibc sufficient.
- Proxy env var names/format generated host-side are correct for Bun/fetch
  (http/https + socks5h all_proxy + NO_PROXY) — only the validator breaks it.
- Shared-home path design is coherent; PID/lock sharing across proot works;
  session-history rotation host-side is copy-truncate (correct vs pipe-pane).

## Suggested fix order for v2.2.2
1. F-01+F-02 whitelist proxy parse (+TOR_FAIL_CLOSED inside, unset no_proxy at top).
2. F-04 tmux: drop remain-on-exit, dead-pane respawn, session-first option order, loud new-session failure.
3. F-03 core-tools verification + marker self-heal; F-05 auto-update rc.
4. F-06 JSONC string-aware validator; F-10 probe mode; F-09 apt lock timeout + tools lock.
5. F-08 arch preflight + hardlink prev + disk guard; F-11 DNS test-and-repair; env LANG/TZ/COLORTERM; F-12 git identity; F-14 config parse; future-timestamp clamps.
6. Tests: feed generated proxy.env through validator; tmux dead-pane scenario;
   inline-comment JSONC; marker-present-tools-missing stub run.
