#!/usr/bin/env python3
"""End-to-end fresh-install simulation for the OpenCode CLI APK launcher.

Runs the REAL run.sh + inside.sh (copied into a fresh sandbox HOME, exactly
where the app puts them: ~/.opencode-apk/) with only the externals stubbed:

  host (Termux side, $PREFIX/bin): apt-get, dpkg, proot-distro, curl,
      git, xz, pkg, termux-wake-lock, termux-setup-storage, getprop, df
      (a tor tripwire stub records any call: v2.3.0 removed Tor/IP;
      v2.5.0 auto-pair: managed service on 127.0.0.1:4096 +
      fresh pair code -> web-pair-url, then web-ready)
  guest (Debian side, ~/.opencode/bin): apt-get, dpkg, curl, tmux, git,
      getent, rg/unzip/zip/rsync/tree/sqlite3/htop, df

Everything else is real: installer viewer, background install daemon
(spawn_detached), install-state file, stage logic, Debian download chain
(LXC index parse -> resumable download -> SHA256SUMS verify -> proot-distro
install), inside.sh tools/OpenCode install (official installer script is
served by the curl stub and really executed), project init, hidden-vault
snapshot (real tar.gz), and the post-install OpenCode Web launch through tmux.

Cases:
  1. Fresh install: all 7 stages complete in order, installed marker,
     ~/opencodefiles project, vault snapshot, install-state done/100,
     and OpenCode auto-launches in the project afterwards.
  2. Viewer killed mid-stage (slow Linux-tools stage): daemon keeps
     running in background, reopened viewer reattaches to the SAME daemon,
     the stage executes exactly once, install completes.
  3. Slow daemon start (state file delayed >3s, the v2.2.5 device bug):
     viewer must NOT fall back to inline install and no stage may run
     twice.
  4. Launch after install: version probe, `run <args>` / `cli <args>`
     execute the TUI inside ~/opencodefiles, and default `run` starts
     OpenCode Web via the managed service + auto-pair (no connect page).
  5. No motd/bootstrap/daemon chatter on the viewer's stdout (or stderr):
     only banner/dashboard/success/launch lines.

Deterministic and fast (<120s total; typically ~30s). No network.

Usage:  python3 tests/e2e_install_sim.py [--keep]
Exit code 0 = all checks passed.
"""
import argparse
import hashlib
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
SRC_RUN = HERE.parent / "termux-app/app/src/main/assets/opencode/run.sh"
SRC_INSIDE = HERE.parent / "termux-app/app/src/main/assets/opencode/inside.sh"

STAGES = [
    "Storage + hidden vault",
    "Termux packages",
    "Debian Linux download",
    "Linux tools",
    "Official OpenCode Web (latest)",
    "Project ~/opencodefiles",
    "Hidden vault snapshot",
]
# Stage 0 (storage) is interactive in the viewer, so install.log headers
# start at stage 1.
LOG_STAGES = STAGES[1:]

ROOTFS_CONTENT = "fake-debian-rootfs\n" * 100
ROOTFS_SHA = hashlib.sha256(ROOTFS_CONTENT.encode()).hexdigest()

CHATTER = [
    r"pkg search", r"termux-change-repo", r"Working with packages",
    r"Subscribing to additional repositories", r"bootstrap second stage",
    r"postinst maintainer", r"update-alternatives",
    r"Install daemon detached", r"Could not spawn install daemon",
    r"running installer inline", r"detached via",
    r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} ",
]
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")

RESULTS = []


def check(name, ok, detail=""):
    RESULTS.append((name, bool(ok), detail))
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  [{detail}]" if detail and not ok else ""))
    return bool(ok)


def stub(path, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/bash\n" + body)
    path.chmod(0o755)
    return path


class Sandbox:
    """Fresh HOME/PREFIX/VAULT/FILES_ROOT in /tmp with stubbed externals."""

    def __init__(self, base, name):
        self.root = pathlib.Path(base) / name
        self.files = self.root / "files"          # OPENCODE_FILES_ROOT
        self.home = self.files / "home"
        self.prefix = self.files / "usr"          # PREFIX
        self.vault = self.root / "vault"          # OPENCODE_VAULT
        self.state = self.home / ".opencode-apk"
        self.project = self.home / "opencodefiles"
        self.templates = self.root / "stub-templates"
        self.host_log = self.root / "calls-host.log"
        self.inside_log = self.root / "calls-inside.log"
        for d in (self.home, self.prefix / "bin", self.vault, self.state,
                  self.home / ".opencode/bin", self.templates):
            d.mkdir(parents=True, exist_ok=True)
        # Real scripts, where the app installs them.
        shutil.copy(SRC_RUN, self.state / "run.sh")
        shutil.copy(SRC_INSIDE, self.state / "inside.sh")
        (self.state / "config.env").write_text(
            "UPDATE_CHECK=0\nVAULT_ENABLED=1\nUI_ENABLED=1\n")
        self.env = {
            "HOME": str(self.home),
            "PREFIX": str(self.prefix),
            "OPENCODE_VAULT": str(self.vault),
            "OPENCODE_FILES_ROOT": str(self.files),
            "PATH": f"{self.prefix}/bin:/usr/bin:/bin",
            "TERM": "xterm-256color",
            "LANG": "C.UTF-8",
        }
        self._host_stubs()
        self._inside_stubs()

    # ------------------------------------------------------------ stubs
    def _host_stubs(self):
        b, t, log = self.prefix / "bin", self.templates, self.host_log
        # df: /tmp on the test VM is small; report a phone-like free space
        # so preflight/vault disk guards exercise their happy path.
        stub(b / "df", "echo 'Filesystem 1K-blocks Used Available Use% Mounted on'\n"
                       "echo 'overlay 157267968 6329308 149974292 5% /'\n")
        # Sim is an arm64 phone even on an x86_64 test host (v2.7.0
        # arch preflight compares uname -m against dpkg arch).
        stub(b / "uname", """
case "$*" in
  *-m*) echo aarch64;;
  *) exec /bin/uname "$@";;
esac
""")
        stub(b / "dpkg", """
case "$*" in
  *--print-architecture*) echo arm64;;
  *--audit*) ;;
esac
exit 0
""")
        stub(b / "pkg", f'echo "pkg $*" >> {log}\nexit 0\n')
        stub(b / "termux-setup-storage", "exit 0\n")
        stub(b / "termux-battery-status",
             "echo '{\"percentage\": 90, \"status\": \"CHARGING\"}'\n")
        stub(b / "getprop", "echo Asia/Tehran\n")
        # Slow-daemon-start simulation (case 3): when the marker file
        # exists and an ancestor is the install daemon, wake-lock takes
        # 4s, delaying the daemon's first install-state write past the
        # viewer's spawn wait (the v2.2.5 device bug).
        stub(b / "termux-wake-lock", f"""
if [ -f "$HOME/.opencode-apk/sim-slow-daemon" ]; then
  p=$PPID
  for i in 1 2 3 4 5 6; do
    cmd=$(tr '\\0' ' ' < /proc/$p/cmdline 2>/dev/null)
    case "$cmd" in *install-daemon*) /bin/sleep 4; break;; esac
    p=$(awk '{{print $4}}' /proc/$p/stat 2>/dev/null)
    [ -n "$p" ] && [ "$p" != "0" ] || break
  done
fi
exit 0
""")
        # Templates installed by the apt-get stub (like real packages).
        stub(t / "curl", f"""
echo "curl $*" >> {log}
out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2;;
    -*) shift;;
    *) url="$1"; shift;;
  esac
done
case "$url" in
  *SHA256SUMS) echo "{ROOTFS_SHA}  rootfs.tar.xz";;
  *rootfs.tar.xz)
    if [ -n "$out" ]; then
      for i in $(seq 1 100); do echo fake-debian-rootfs; done > "$out"
    fi;;
  *images/debian/bookworm/arm64/default/)
    echo '<a href="20261218_05%3A24/">20261218_05:24/</a>';;
  *) ;;
esac
exit 0
""")
        stub(t / "proot-distro", f"""
echo "proot-distro $*" >> {log}
case "$1" in
  login)
    if [ "$2" = "--help" ]; then
      echo "usage: proot-distro login [--shared-home] [--shared-tmp] [--kernel K] [--work-dir D] debian -- cmd"
      exit 0
    fi
    shift
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do shift; done
    shift  # --
    shift  # /bin/bash
    shift  # /root/.opencode-apk/inside.sh
    exec env OPENCODE_INSIDE_HOME="$HOME" HOME="$HOME" \\
      /bin/bash "$HOME/.opencode-apk/inside.sh" "$@"
    ;;
  install)
    echo "proot-install $*" >> {log}
    r="$PREFIX/var/lib/proot-distro/containers/debian/rootfs"
    mkdir -p "$r/bin" "$r/etc/apt" "$r/etc/ssl/certs" "$r/root"
    printf '#!/bin/bash\\nexit 0\\n' > "$r/bin/bash"; chmod +x "$r/bin/bash"
    echo 12 > "$r/etc/debian_version"
    echo "nameserver 8.8.8.8" > "$r/etc/resolv.conf"
    echo "deb http://deb.debian.org/debian bookworm main" > "$r/etc/apt/sources.list"
    : > "$r/etc/ssl/certs/ca-certificates.crt"
    echo "Installing 'debian'..."
    exit 0;;
  remove)
    rm -rf "$PREFIX/var/lib/proot-distro/containers/debian" \\
           "$PREFIX/var/lib/proot-distro/installed-rootfs/debian"
    exit 0;;
  *) exit 0;;
esac
""")
        stub(b / "tor", f'echo "tor $*" >> {log}\nexit 1\n')  # tripwire: must never run
        stub(t / "git", f'echo "git $*" >> {log}\nexit 0\n')
        stub(t / "xz", "exit 0\n")
        stub(t / "setsid", 'exec /usr/bin/setsid "$@"\n')
        stub(b / "apt-get", f"""
echo "apt-get $*" >> {log}
case "$*" in
  *--print-uris*)
    echo "'https://example.invalid/pkg.deb' pkg.deb 5242880 MD5Sum:0123456789abcdef"
    exit 0;;
esac
for a in "$@"; do
  case "$a" in
    update) echo "Hit:1 https://packages-cf.termux.dev/apt/termux-main stable InRelease";;
    proot-distro|curl|git) cp {t}/$a "$PREFIX/bin/$a"; chmod +x "$PREFIX/bin/$a";;
    xz-utils) cp {t}/xz "$PREFIX/bin/xz"; chmod +x "$PREFIX/bin/xz";;
    util-linux) cp {t}/setsid "$PREFIX/bin/setsid"; chmod +x "$PREFIX/bin/setsid";;
  esac
done
exit 0
""")

    def _inside_stubs(self):
        b, log = self.home / ".opencode/bin", self.inside_log
        stub(b / "df", "echo 'Filesystem 1K-blocks Used Available Use% Mounted on'\n"
                       "echo 'overlay 157267968 6329308 149974292 5% /'\n")
        # Sim is an arm64 phone even on an x86_64 test host (v2.7.0
        # arch preflight compares uname -m against dpkg arch).
        stub(b / "uname", """
case "$*" in
  *-m*) echo aarch64;;
  *) exec /bin/uname "$@";;
esac
""")
        stub(b / "dpkg", """
case "$*" in
  *--print-architecture*) echo arm64;;
  *--audit*) ;;
esac
exit 0
""")
        stub(b / "getent", "echo '1.2.3.4 deb.debian.org'\nexit 0\n")
        for tool in ("rg", "unzip", "zip", "rsync", "tree", "sqlite3", "htop"):
            stub(b / tool, "exit 0\n")
        stub(b / "git", f"""
echo "git $*" >> {log}
case "$*" in
  *"init "*|init\\ *)
    for last; do :; done
    mkdir -p "$last/.git";;
  *"--get-all"*|*"--get "*) exit 1;;
esac
exit 0
""")
        stub(b / "apt-get", f"""
echo "apt-get $*" >> {log}
case "$*" in
  *--dry-run*) echo "Need to get 43.0 MB of archives."; exit 0;;
  *" update"*|*"update "*) echo "Hit:1 http://deb.debian.org/debian bookworm InRelease"; exit 0;;
esac
# Slow Linux-tools stage (case 2): first core-tools install sleeps.
case "$*" in
  *ripgrep*)
    if [ -f "$HOME/.opencode-apk/sim-slow-tools" ]; then
      rm -f "$HOME/.opencode-apk/sim-slow-tools"
      echo "sim: slow tools stage sleeping" >> {log}
      /bin/sleep 8
    fi;;
esac
mkdir -p "$HOME/.opencode-apk/apt-archives.test"
head -c 1048576 /dev/zero > "$HOME/.opencode-apk/apt-archives.test/pkg.deb" 2>/dev/null
echo "Get:1 http://deb.debian.org/debian bookworm/main arm64 pkg [43.0 MB]"
echo "Setting up pkg (1.0) ..."
exit 0
""")
        # Official OpenCode installer, served by the curl stub and really
        # executed by inside.sh (download-then-execute path).
        stub(b / "curl", f"""
echo "curl $*" >> {log}
out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2;;
    -*) shift;;
    *) url="$1"; shift;;
  esac
done
case "$url" in
  *127.0.0.1:4096/api/info*)
    [ -f "$HOME/.opencode-apk/sim-service-running" ] || exit 7
    echo '{{"version":"1.2.3","capabilities":{{}}}}';;
  *127.0.0.1:4096/api/pair*)
    [ -f "$HOME/.opencode-apk/sim-service-running" ] || exit 7
    echo '{{"code":"SIMPAIRCODE123456","expires_in":300}}';;
  *127.0.0.1:4096/auth/connect/*)
    [ -f "$HOME/.opencode-apk/sim-service-running" ] || exit 7
    echo '{{"token":"simtoken"}}';;
  *127.0.0.1:4096/api/location*)
    echo "{{\\"directory\\":\\"$HOME/opencodefiles\\"}}";;
  *127.0.0.1:4096/api/project*)
    echo '[{{"id":"sim"}}]';;
  *127.0.0.1:4096/*|*127.0.0.1:4096)
    [ -f "$HOME/.opencode-apk/sim-service-running" ] || exit 7
    echo '<html><script src="boot.js"></script><div class="shell-skeleton"></div></html>';;
  *opencode.ai/v2/install)
    cat > "$out" <<'INSTALLER'
#!/bin/bash
# fake official OpenCode installer (sim) -- padding padding padding
# padding padding padding padding padding padding padding padding
# padding padding padding padding padding padding padding padding
# padding padding padding padding padding padding padding padding
# padding padding padding padding padding padding padding padding
# padding padding padding padding padding padding padding padding
# padding padding padding padding padding padding padding padding
# padding padding padding padding padding padding padding padding
# padding padding padding padding padding padding padding padding
# padding padding padding padding padding padding padding padding
# padding padding padding padding padding padding padding padding
mkdir -p "$HOME/.opencode/bin"
cat > "$HOME/.opencode/bin/opencode" <<'OCBIN'
#!/bin/bash
if [ "${{1:-}} ${{2:-}} ${{3:-}}" = "service set password" ]; then
  echo "cwd=$PWD args=service set password <len=${{#4}}>" >> "$HOME/.opencode-apk/opencode-ran.log"
else
  echo "cwd=$PWD args=$*" >> "$HOME/.opencode-apk/opencode-ran.log"
fi
if [ "${{1:-}}" = "--version" ]; then echo "1.2.3"; exit 0; fi
STATE="$HOME/.opencode-apk"
if [ "${{1:-}}" = "service" ]; then
  case "${{2:-}}" in
    get)
      if [ "${{3:-}}" = "password" ]; then
        cat "$STATE/sim-service-password" 2>/dev/null || echo ""
      elif [ -f "$STATE/sim-service-configured" ]; then
        echo '{{"port":4096,"hostname":"127.0.0.1"}}'
      else echo '{{}}'; fi;;
    set)
      case "${{3:-}}" in
        password) printf '%s' "${{4:-}}" > "$STATE/sim-service-password"
          echo "service-set-password-len=${{#4}}" >> "$STATE/opencode-ran.log";;
        port|hostname) : > "$STATE/sim-service-configured";;
      esac;;
    start)
      : > "$STATE/sim-service-running"
      # Capture pair/ready files (watchdog deletes them on TERM),
      # then stop the watchdog ($PPID) so the sim can finish.
      ( wpid=$PPID; i=0
        while [ $i -lt 100 ]; do
          [ -f "$STATE/web-pair-url" ] && [ -f "$STATE/web-ready" ] && break
          i=$((i+1)); /bin/sleep 0.2
        done
        cp "$STATE/web-pair-url" "$STATE/sim-pair-url-capture" 2>/dev/null
        stat -c %a "$STATE/web-pair-url" > "$STATE/sim-pair-mode" 2>/dev/null
        cp "$STATE/web-ready" "$STATE/sim-ready-capture" 2>/dev/null
        kill -TERM "$wpid" 2>/dev/null
        for d in /proc/[0-9]*; do
          pp=$(awk '{{print $4}}' "$d/stat" 2>/dev/null)
          [ "$pp" = "$wpid" ] && kill "${{d#/proc/}}" 2>/dev/null
        done
      ) >/dev/null 2>&1 & ;;
    stop) rm -f "$STATE/sim-service-running";;
  esac
  exit 0
fi
if [ "${{1:-}}" = "pair" ]; then
  [ -f "$STATE/sim-service-running" ] || exit 1
  echo "Open a link to connect. Links work once and expire in 5 minutes."
  echo "  http://127.0.0.1:4096/auth/connect/SIMPAIRCODE123456"
  exit 0
fi
if [ "${{1:-}}" = "serve" ]; then
  : > "$STATE/sim-service-running"
  echo "serve-user=${{OPENCODE_SERVER_USERNAME:-}} serve-pass-len=${{#OPENCODE_SERVER_PASSWORD}}" >> "$HOME/.opencode-apk/opencode-ran.log"
  ( wpid=$PPID; i=0
    while [ $i -lt 150 ]; do
      [ -f "$STATE/web-pair-url" ] && [ -f "$STATE/web-ready" ] && break
      i=$((i+1)); /bin/sleep 0.2
    done
    cp "$STATE/web-pair-url" "$STATE/sim-pair-url-capture" 2>/dev/null
    stat -c %a "$STATE/web-pair-url" > "$STATE/sim-pair-mode" 2>/dev/null
    cp "$STATE/web-ready" "$STATE/sim-ready-capture" 2>/dev/null
    kill -TERM "$wpid" 2>/dev/null
  ) >/dev/null 2>&1 &
  while :; do /bin/sleep 1; done
fi
exit 0
OCBIN
printf '#'
head -c 1100000 /dev/zero | tr '\\0' 'x' >> "$HOME/.opencode/bin/opencode"
printf '\\n' >> "$HOME/.opencode/bin/opencode"
chmod +x "$HOME/.opencode/bin/opencode"
echo "OpenCode installed (sim)"
INSTALLER
    ;;
  *opencode.ai/update/api/latest*) echo '{{"version":"1.2.3"}}';;
  *) ;;
esac
exit 0
""")
        stub(b / "tmux", f"""
echo "tmux $*" >> {log}
sess="$HOME/.opencode-apk/tmux-session"
case "$1" in
  has-session) [ -f "$sess" ];;
  new-session)
    dir="$HOME/opencodefiles"; cmd=""
    shift
    while [ $# -gt 0 ]; do
      case "$1" in
        -c) dir="$2"; shift 2;;
        -s) shift 2;;
        -*) shift;;
        *) cmd="$1"; shift;;
      esac
    done
    : > "$sess"
    ( cd "$dir" && /bin/bash -c "$cmd" </dev/null )
    exit $?;;
  list-panes) echo "%1 0";;
  *) exit 0;;
esac
""")

    # ------------------------------------------------------------ helpers
    def run_viewer(self, args=("auto",), timeout=90):
        """Run run.sh like the app does (non-tty viewer)."""
        try:
            r = subprocess.run(
                ["/bin/bash", str(self.state / "run.sh"), *args],
                capture_output=True, text=True, timeout=timeout,
                env=self.env, stdin=subprocess.DEVNULL)
            return r.returncode, r.stdout, r.stderr
        except subprocess.TimeoutExpired as e:
            return "TIMEOUT", e.stdout or "", e.stderr or ""

    def install_state(self):
        f = self.state / "install-state"
        if not f.exists():
            return {}
        out = {}
        for line in f.read_text(errors="replace").splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                out[k] = v
        return out

    def log_text(self, which):
        f = self.host_log if which == "host" else self.inside_log
        return f.read_text(errors="replace") if f.exists() else ""

    def count(self, which, pattern):
        return len(re.findall(pattern, self.log_text(which), re.M))

    def wait_state(self, pred, timeout=60):
        deadline = time.time() + timeout
        while time.time() < deadline:
            st = self.install_state()
            if st and pred(st):
                return st
            time.sleep(0.2)
        return self.install_state()


def chatter_lines(text):
    clean = ANSI.sub("", text)
    bad = []
    for line in clean.splitlines():
        s = line.strip()
        if s and any(re.search(p, s) for p in CHATTER):
            bad.append(s)
    return bad


# ------------------------------------------------------------------ cases
def case_fresh_install(base):
    print("\n== Case 1: fresh install, all 7 stages ==")
    sb = Sandbox(base, "case1")
    rc, out, err = sb.run_viewer(timeout=90)
    check("1. viewer exits 0", rc == 0, f"rc={rc} err={err[-300:]}")
    st = sb.install_state()
    check("1. install-state done/100",
          st.get("status") == "done" and st.get("pct") == "100", f"state={st}")
    check("1. installed marker", (sb.state / "installed").exists())
    install_log = (sb.state / "install.log").read_text(errors="replace") \
        if (sb.state / "install.log").exists() else ""
    headers = re.findall(r"^=== (.+?) ::", install_log, re.M)
    check("1. stages ran in order (install.log headers)",
          headers == LOG_STAGES, f"headers={headers}")
    clean = ANSI.sub("", out)
    for label in ["Storage", "Base packages", "Debian", "Linux tools",
                  "OpenCode", "Workspace", "Backup"]:
        check(f"1. dashboard shows stage '{label}'", label in clean)
    check("1. dashboard success screen", "Setup complete" in clean)
    check("1. direct connection, tor never invoked (IP system removed)",
          "direct connection" in clean
          and not re.search(r"^tor ", sb.log_text("host"), re.M),
          f"host calls tor={[l for l in sb.log_text('host').splitlines() if l.startswith('tor')]}")
    check("1. project created with starter files",
          (sb.project / "README.md").exists()
          and (sb.project / "AGENTS.md").exists()
          and (sb.project / "opencode.json").exists())
    snap = sb.vault / "system.tar.gz"
    ok_snap, names = snap.exists() and snap.stat().st_size > 0, []
    if ok_snap:
        try:
            with tarfile.open(snap, "r:gz") as tf:
                names = tf.getnames()
        except Exception as e:  # noqa: BLE001
            ok_snap, names = False, [str(e)]
    check("1. vault snapshot exists, valid tar.gz, holds project",
          ok_snap and any(n.endswith("opencodefiles/README.md") for n in names),
          f"snap={snap} names={names[:5]}")
    check("1. Debian rootfs installed via download chain",
          (sb.prefix / "var/lib/proot-distro/containers/debian/rootfs/etc/debian_version").exists()
          and sb.count("host", r"^proot-install ") == 1,
          f"proot-installs={sb.count('host', r'^proot-install ')}")
    oc = sb.home / ".opencode/bin/opencode"
    check("1. OpenCode binary installed (>1MB)",
          oc.exists() and oc.stat().st_size > 1048576)
    ran = (sb.state / "opencode-ran.log").read_text(errors="replace") \
        if (sb.state / "opencode-ran.log").exists() else ""
    check("1. foreground serve in project cwd after install (no daemon)",
          f"cwd={sb.project} args=serve --hostname 127.0.0.1 --port 4096" in ran
          and bool(re.search(r"serve-pass-len=(3[2-9]|[4-9][0-9]+)", ran))
          and "args=service set password" not in ran
          and "args=pair" not in ran,
          f"ran={ran.strip()[:400]}")
    pair_cap = (sb.state / "sim-pair-url-capture").read_text(errors="replace").strip() \
        if (sb.state / "sim-pair-url-capture").exists() else ""
    pair_mode = (sb.state / "sim-pair-mode").read_text(errors="replace").strip() \
        if (sb.state / "sim-pair-mode").exists() else ""
    ready_cap = (sb.state / "sim-ready-capture").read_text(errors="replace") \
        if (sb.state / "sim-ready-capture").exists() else ""
    check("1. auto-pair: API-minted code -> web-pair-url #pair=CODE 0600",
          pair_cap == "http://127.0.0.1:4096/#pair=SIMPAIRCODE123456"
          and pair_mode == "600",
          f"pair={pair_cap!r} mode={pair_mode!r}")
    check("1. web-ready published after pair (auth=pair)",
          ready_cap.startswith("http://127.0.0.1:4096")
          and "auth=pair" in ready_cap and "gen=" in ready_cap,
          f"ready={ready_cap.strip()!r}")
    web_url = (sb.state / "web-url").read_text(errors="replace").strip() \
        if (sb.state / "web-url").exists() else ""
    check("1. web-url written for WebView",
          web_url == "http://127.0.0.1:4096", f"web-url={web_url!r}")
    pw_file = sb.state / "web-password"
    pw = pw_file.read_text(errors="replace").strip() if pw_file.exists() else ""
    check("1. web-password file 0600, >=16 chars",
          len(pw) >= 16 and (pw_file.stat().st_mode & 0o777) == 0o600,
          f"len={len(pw)} mode={oct(pw_file.stat().st_mode & 0o777) if pw_file.exists() else 'missing'}")
    logs = ran + install_log
    backend = (sb.state / "backend.log").read_text(errors="replace") \
        if (sb.state / "backend.log").exists() else ""
    check("1. web password + pair code never logged",
          bool(pw) and pw not in logs + backend
          and "SIMPAIRCODE123456" not in logs + backend + out + err)
    # Re-snapshot with web secrets on disk: the vault archive must
    # exclude web-password/web-pair-url/web-ready/web-url. Plant the
    # runtime files (watchdog cleanup removed them) to prove it.
    (sb.state / "web-pair-url").write_text(
        "http://127.0.0.1:4096/#pair=SIMPAIRCODE123456\n")
    (sb.state / "web-ready").write_text("http://127.0.0.1:4096\nauth=pair\n")
    rc2, _o2, _e2 = sb.run_viewer(("snapshot",), timeout=90)
    names2 = []
    if snap.exists():
        try:
            with tarfile.open(snap, "r:gz") as tf:
                names2 = tf.getnames()
        except Exception:  # noqa: BLE001
            names2 = []
    check("1. vault snapshot excludes web-password/web-pair-url/web-ready/web-url",
          rc2 == 0 and bool(names2)
          and not any(n.endswith(("web-password", "web-pair-url",
                                  "web-ready", "web-url"))
                      for n in names2),
          f"rc={rc2} web-names={[n for n in names2 if 'web-' in n]}")
    return sb, out, err


def case_kill_viewer(base):
    print("\n== Case 2: viewer killed mid-stage, daemon continues, reattach ==")
    sb = Sandbox(base, "case2")
    (sb.state / "sim-slow-tools").touch()  # Linux-tools stage sleeps 8s
    viewer = subprocess.Popen(
        ["/bin/bash", str(sb.state / "run.sh"), "auto"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        env=sb.env, stdin=subprocess.DEVNULL, start_new_session=True)
    st = sb.wait_state(lambda s: s.get("stage_idx") == "3"
                       and s.get("status") == "running", timeout=45)
    daemon_pid = int(st.get("pid") or 0)
    check("2. daemon reached slow Linux-tools stage",
          daemon_pid > 0 and st.get("stage") == "Linux tools", f"state={st}")
    # Close the app: kill the viewer's whole process group. The daemon
    # is detached (own session) and must survive.
    os.killpg(viewer.pid, signal.SIGTERM)
    try:
        viewer.wait(timeout=10)
    except subprocess.TimeoutExpired:
        os.killpg(viewer.pid, signal.SIGKILL)
        viewer.wait(timeout=10)
    time.sleep(1)
    alive = daemon_pid > 0 and pathlib.Path(f"/proc/{daemon_pid}").exists()
    check("2. daemon survives viewer/app close", alive, f"pid={daemon_pid}")
    rc, out, err = sb.run_viewer(timeout=90)  # reopen: reattach
    check("2. reopened viewer completes install", rc == 0,
          f"rc={rc} err={err[-300:]}")
    st2 = sb.install_state()
    check("2. same daemon finished (pid unchanged, done/100)",
          st2.get("pid") == str(daemon_pid) and st2.get("status") == "done"
          and st2.get("pct") == "100", f"before={daemon_pid} after={st2}")
    tools_logins = sb.count("host", r"proot-distro login .*install-tools")
    stage1 = len([l for l in sb.log_text("inside").splitlines()
                  if "ripgrep" in l and "--dry-run" not in l])
    check("2. Linux-tools stage executed exactly once",
          tools_logins == 1 and stage1 == 1,
          f"logins={tools_logins} apt-stage1={stage1}")


def case_slow_daemon(base):
    print("\n== Case 3: slow daemon start (>3s state delay, v2.2.5 bug) ==")
    sb = Sandbox(base, "case3")
    (sb.state / "sim-slow-daemon").touch()
    rc, out, err = sb.run_viewer(timeout=120)
    backend = (sb.state / "backend.log").read_text(errors="replace") \
        if (sb.state / "backend.log").exists() else ""
    inline = "running installer inline" in (out + err + backend)
    check("3. no inline fallback on slow daemon start", not inline,
          "viewer fell back to inline install")
    # Prove the delay really happened (spawn -> daemon state write),
    # so this case can never silently stop exercising the bug.
    ts = {}
    for line in backend.splitlines():
        m = re.match(r"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) (.*)", line)
        if not m:
            continue
        when = time.mktime(time.strptime(m.group(1), "%Y-%m-%d %H:%M:%S"))
        if "Install daemon detached" in m.group(2):
            ts.setdefault("spawn", when)
        if "Install daemon started" in m.group(2):
            ts.setdefault("started", when)
    delay = ts.get("started", 0) - ts.get("spawn", 0)
    check("3. daemon state really delayed >3s (bug actually exercised)",
          delay >= 3, f"delay={delay}s ts={ts}")
    st = sb.install_state()
    check("3. install completes done/100",
          rc == 0 and st.get("status") == "done" and st.get("pct") == "100",
          f"rc={rc} state={st}")
    counts = {
        "proot-install": sb.count("host", r"^proot-install "),
        "login install-tools": sb.count("host", r"proot-distro login .*install-tools"),
        "login install-opencode": sb.count("host", r"proot-distro login .*install-opencode"),
    }
    check("3. every stage executed exactly once (no duplicates)",
          all(v == 1 for v in counts.values()), f"counts={counts}")


def case_launch(sb):
    print("\n== Case 4: launch after install ==")
    rc, out, err = sb.run_viewer(("version",), timeout=60)
    check("4. version probe works", rc == 0 and "1.2.3" in out,
          f"rc={rc} out={out.strip()[:200]}")
    rc, out, err = sb.run_viewer(("run", "--sim-arg", "hello"), timeout=60)
    ran = (sb.state / "opencode-ran.log").read_text(errors="replace") \
        if (sb.state / "opencode-ran.log").exists() else ""
    check("4. run <args> executes OpenCode TUI in ~/opencodefiles with args",
          rc == 0 and f"cwd={sb.project} args=--sim-arg hello" in ran,
          f"rc={rc} ran={ran.strip()[-200:]}")
    rc, out, err = sb.run_viewer(("cli", "--sim-cli"), timeout=60)
    ran = (sb.state / "opencode-ran.log").read_text(errors="replace")
    check("4. oc cli preserved: cli <args> executes TUI, not service",
          rc == 0 and f"cwd={sb.project} args=--sim-cli" in ran,
          f"rc={rc} ran={ran.strip()[-200:]}")
    # Default run = Web auto-pair. Drop the stub tmux session and
    # mark the managed service stopped so a fresh configure/start/
    # pair cycle runs instead of attaching to the old session.
    (sb.state / "tmux-session").unlink(missing_ok=True)
    (sb.state / "sim-service-running").unlink(missing_ok=True)
    start_before = ran.count("args=serve --hostname")
    setpw_before = ran.count("args=service set password")
    rc, out, err = sb.run_viewer(("run",), timeout=60)
    ran = (sb.state / "opencode-ran.log").read_text(errors="replace")
    web_url = (sb.state / "web-url").read_text(errors="replace").strip() \
        if (sb.state / "web-url").exists() else ""
    pair_cap = (sb.state / "sim-pair-url-capture").read_text(errors="replace").strip() \
        if (sb.state / "sim-pair-url-capture").exists() else ""
    check("4. default run: foreground serve + fresh auto-pair on 127.0.0.1:4096",
          ran.count("args=serve --hostname") == start_before + 1
          and web_url == "http://127.0.0.1:4096"
          and pair_cap == "http://127.0.0.1:4096/#pair=SIMPAIRCODE123456"
          and "SIMPAIRCODE123456" not in out + err,
          f"rc={rc} serve {start_before}->{ran.count('args=serve --hostname')} "
          f"web-url={web_url!r}")
    check("4. no managed-daemon configure in primary path",
          ran.count("args=service set password") == setpw_before == 0,
          f"setpw {setpw_before}->{ran.count('args=service set password')}")


def case_chatter(out, err):
    print("\n== Case 5: no unneeded text on the installer screen ==")
    bad_out = chatter_lines(out)
    check("5. viewer stdout free of motd/bootstrap/daemon chatter",
          not bad_out, f"lines={bad_out[:5]}")
    bad_err = chatter_lines(err)
    check("5. viewer stderr free of daemon chatter (same terminal on device)",
          not bad_err, f"lines={bad_err[:5]}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--keep", action="store_true",
                    help="keep the /tmp sandbox even on success")
    args = ap.parse_args()
    for src in (SRC_RUN, SRC_INSIDE):
        if not src.exists():
            print(f"FAIL  missing source script: {src}")
            return 1
    digest = hashlib.sha256(SRC_RUN.read_bytes()).hexdigest()[:12]
    print(f"run.sh sha256:{digest}  inside.sh "
          f"sha256:{hashlib.sha256(SRC_INSIDE.read_bytes()).hexdigest()[:12]}")
    base = tempfile.mkdtemp(prefix="oc-e2e-")
    print(f"sandbox: {base}")
    started = time.time()
    try:
        sb, out, err = case_fresh_install(base)
        case_kill_viewer(base)
        case_slow_daemon(base)
        case_launch(sb)
        case_chatter(out, err)
    finally:
        elapsed = time.time() - started
    failed = [r for r in RESULTS if not r[1]]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} checks passed "
          f"in {elapsed:.1f}s")
    if failed:
        print("FAILED:")
        for name, _ok, detail in failed:
            print(f"  - {name}" + (f"  [{detail}]" if detail else ""))
        print(f"sandbox kept for inspection: {base}")
        return 1
    if args.keep:
        print(f"sandbox kept: {base}")
    else:
        shutil.rmtree(base, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
