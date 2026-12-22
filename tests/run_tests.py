#!/usr/bin/env python3
"""v2.4 backend tests: unit-extract pure functions + sandbox mode runs.
No Android device needed. Exit non-zero on any failure."""
import os, re, shutil, subprocess, sys, tempfile, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
RUN = ROOT / "termux-app/app/src/main/assets/opencode/run.sh"
INSIDE = ROOT / "termux-app/app/src/main/assets/opencode/inside.sh"
passed = failed = 0

def check(name, cond, extra=""):
    global passed, failed
    if cond:
        passed += 1; print(f"  ok   {name}")
    else:
        failed += 1; print(f"  FAIL {name} {extra}")

def extract(path, names):
    text = path.read_text()
    out = []
    for name in names:
        m = re.search(rf"^{name}\(\) \{{.*?^\}}", text, re.S | re.M)
        assert m, f"function {name} not found in {path}"
        out.append(m.group(0))
    return "\n".join(out)

def bash(script, env=None, timeout=60):
    e = dict(os.environ); e.update(env or {})
    return subprocess.run(["bash", "-c", script], capture_output=True,
                          text=True, timeout=timeout, env=e)

tmp = tempfile.mkdtemp(prefix="oc-test-")
home = pathlib.Path(tmp) / "home"; prefix = pathlib.Path(tmp) / "prefix"
vault = pathlib.Path(tmp) / "vault"; stub = pathlib.Path(tmp) / "stub"
for d in (home, prefix / "bin", vault, stub):
    d.mkdir(parents=True)
for name in ("termux-wake-lock", "termux-setup-storage", "proot-distro",
             "apt-get", "dpkg", "getprop", "curl"):
    f = stub / name
    f.write_text("#!/bin/bash\nexit 0\n"); f.chmod(0o755)
env = {"HOME": str(home), "PREFIX": str(prefix), "OPENCODE_VAULT": str(vault),
       "PATH": f"{stub}:/usr/bin:/bin"}

print("== syntax ==")
for f in (RUN, INSIDE):
    r = bash(f"bash -n {f}")
    check(f"bash -n {f.name}", r.returncode == 0, r.stderr)

print("== unit: config / locks / tar safety ==")
funcs = extract(RUN, ["is_uint", "pid_is", "atomic_write", "atomic_echo",
                      "lock_acquire", "lock_release",
                      "config_valid", "parse_config", "tar_members_safe"])
# CONFIG_KEYS line
m = re.search(r'^CONFIG_KEYS=.*$', RUN.read_text(), re.M)
script = f'''
set -u
STATE="{tmp}/state"; mkdir -p "$STATE"
{m.group(0)}
{funcs}
printf 'AUTO_COMMIT=0\\nUPDATE_CHECK=1\\n' > "$STATE/cfg"
config_valid "$STATE/cfg" && echo cfg-ok
printf 'X=$(touch {tmp}/pwned)\\n' > "$STATE/cfg2"
config_valid "$STATE/cfg2" || echo cfg-injection-rejected
printf 'AUTO_COMMIT=0\\nAUTO_COMMIT=1\\n' > "$STATE/cfg3"
config_valid "$STATE/cfg3" || echo cfg-dup-rejected
printf 'PATH=/evil\\nAUTO_COMMIT=0\\n' > "$STATE/cfg4"
parse_config "$STATE/cfg4"
[ "$AUTO_COMMIT" = 0 ] && echo parse-whitelist-ok
case "$PATH" in *evil*) echo parse-path-hijacked;; *) echo parse-path-safe;; esac
lock_acquire t1 && echo lock-acquired
lock_acquire t1 || echo lock-held
lock_release t1
lock_acquire t1 && echo lock-reacquired
# owner-checked release: another pid in the lock must survive release
printf '999999\\n' > "$STATE/.lock-t1/pid"
lock_release t1
[ -d "$STATE/.lock-t1" ] && echo lock-owner-release-ok
mkdir -p {tmp}/tree/sub && echo hi > {tmp}/tree/sub/f.txt
tar -czf {tmp}/good.tar.gz -C {tmp}/tree sub
tar_members_safe {tmp}/good.tar.gz && echo tar-good-ok
mkdir -p {tmp}/evil && echo x > {tmp}/evil/x
tar -czf {tmp}/evil.tar.gz -C {tmp} --transform 's|evil|../evil|' evil/x 2>/dev/null
tar_members_safe {tmp}/evil.tar.gz || echo tar-traversal-rejected
'''
r = bash(script, env)
for token in ("cfg-ok", "cfg-injection-rejected", "cfg-dup-rejected",
              "parse-whitelist-ok", "parse-path-safe", "lock-acquired",
              "lock-held", "lock-reacquired", "lock-owner-release-ok",
              "tar-good-ok", "tar-traversal-rejected"):
    check(token, token in r.stdout, r.stdout + r.stderr)
check("no pwned file", not (pathlib.Path(tmp) / "pwned").exists())

print("== unit: lock race (20 contenders, 1 winner) ==")
script = f'''
STATE="{tmp}/state2"; mkdir -p "$STATE"
{extract(RUN, ["is_uint", "pid_is", "lock_acquire", "lock_release"])}
for i in $(seq 1 20); do
  ( if lock_acquire race; then echo winner >> {tmp}/race.log; sleep 2; lock_release race; fi ) &
done
wait
wc -l < {tmp}/race.log
'''
r = bash(script, env)
check("exactly one lock winner", r.stdout.strip().endswith("1"), r.stdout + r.stderr)

print("== sandbox modes: help/config/disk/verify/search ==")
def mode(*args):
    return bash(f"bash {RUN} " + " ".join(args), env)
r = mode("help")
check("help card lists commands", "◆ OpenCode · Commands" in r.stdout
      and "opencode-config" in r.stdout and "opencode-restore" in r.stdout,
      r.stdout[-300:])
check("help shows Web default + oc cli TUI",
      "OpenCode Web (default, in WebView)" in r.stdout
      and "oc cli" in r.stdout and "terminal TUI" in r.stdout,
      r.stdout[-300:])
check("help lists no IP commands",
      "new-ip" not in r.stdout and "ip-check" not in r.stdout,
      r.stdout[-300:])
r = mode("config", "set", "AUTO_COMMIT", "0")
check("config set ok", "AUTO_COMMIT = 0 saved" in r.stdout, r.stdout + r.stderr)
r = mode("config", "get", "AUTO_COMMIT")
check("config get = 0", r.stdout.strip().endswith("0"), r.stdout)
r = mode("config", "set", "TOR_FAIL_CLOSED", "5")
check("removed config key ignored with card", r.returncode == 0
      and "removed in v2.3.0" in r.stdout, r.stdout)
r = mode("config", "set", "PATH", "/evil")
check("config rejects unknown key", r.returncode != 0, r.stdout)
r = mode("disk")
check("disk card", "◆ OpenCode · Disk" in r.stdout and "free" in r.stdout,
      r.stdout + r.stderr)
r = mode("verify")
check("verify card", "◆ OpenCode · Verify" in r.stdout
      and "System snapshot" in r.stdout, r.stdout + r.stderr)
r = mode("status")
check("status card direct connection", "◆ OpenCode · Status" in r.stdout
      and "connection" in r.stdout and "direct" in r.stdout,
      r.stdout + r.stderr)
r = mode("health")
check("health card web URL localhost", "web" in r.stdout and "127.0.0.1" in r.stdout
      and "direct" in r.stdout, r.stdout + r.stderr)
for cmd in ("new-ip", "my-ip", "ip-check", "ip-history", "ip-renew"):
    r = mode(cmd)
    check(f"removed command '{cmd}' shows card", r.returncode == 0
          and "◆ OpenCode · Removed" in r.stdout
          and f"{cmd} was removed in v2.3.0" in r.stdout
          and "direct connection" in r.stdout, r.stdout + r.stderr)
(home / "session-history.log").write_text("hello needle world\n")
r = mode("search-history", "needle")
check("search-history finds", "needle" in r.stdout, r.stdout + r.stderr)

print("== git auto-commit secret/huge pre-filter ==")
proj = home / "opencodefiles"; proj.mkdir(exist_ok=True)
script = f'''
set -u
HOME="{home}"; STATE="{home}/.opencode-apk"; PROJECT="{proj}"
mkdir -p "$STATE" "$PROJECT/sub"
cd "$PROJECT"
git init -q -b main . 2>/dev/null || git init -q .
echo ok > main.py
echo SECRET=1 > sub/.env
echo '{{}}' > sub/credentials.json
echo key > sub/id_rsa
printf 'token = "sk-%s"\n' "$(printf 'FAKE%.0s' 1 2 3 4 5 6)" > config.py
printf 'API_KEY=\\n' > .env.example
dd if=/dev/zero of=big.bin bs=1M count=55 2>/dev/null
AUTO_COMMIT=1
log() {{ echo "LOG: $*"; }}
{extract(RUN, ["is_uint", "ensure_gitignore_safety", "project_auto_commit"])}
project_auto_commit
echo ===COMMITTED===
git show --name-only --format= HEAD
echo ---objects---
git cat-file --batch-all-objects --batch-check='%(objecttype) %(objectsize)' | sort -k2 -n | tail -1
'''
r = bash(script, env, timeout=120)
names = r.stdout.split("===COMMITTED===")[-1]
check("main.py committed", "main.py" in names, names + r.stderr)
check("nested .env not committed", "sub/.env" not in names)
check("credentials not committed", "credentials.json" not in names)
check("id_rsa not committed", "id_rsa" not in names)
check("token file not committed", "config.py" not in names)
check("big.bin not committed", "big.bin" not in names)
check(".env.example committed", ".env.example" in names)
big_obj = [l for l in names.splitlines() if l.startswith("blob")]
check("no huge blob in .git", not big_obj or int(big_obj[-1].split()[1]) < 50_000_000,
      str(big_obj))

print("== JSONC config protection (inside.sh) ==")
check("jsonc_ok present", "jsonc_ok()" in INSIDE.read_text())
script = '''
python3 - <<'PY'
import json, re
text = '{\\n  // comment\\n  "model": "x",\\n}\\n'
t = re.sub(r"/\\*.*?\\*/", "", text, flags=re.S)
t = re.sub(r"(?m)^\\s*//.*$", "", t)
t = re.sub(r",\\s*([}\\]])", r"\\1", t)
print("jsonc-parses", json.loads(t)["model"])
PY
'''
r = bash(script, env)
check("jsonc parses", "jsonc-parses x" in r.stdout, r.stdout + r.stderr)

print("== static gates ==")
run_text, inside_text = RUN.read_text(), INSIDE.read_text()
check("no curl|bash", "curl" not in [l for l in inside_text.splitlines() if "| bash" in l][0] if "| bash" in inside_text else True)
check("version 2.7.0 in run.sh", 'APP_VERSION="2.7.0"' in run_text)
check("multi-arch LXC (arm64+amd64, 32-bit rejected)",
      "lxc_arch" in run_text and "bookworm/$lxc_arch" in run_text
      and "64-bit phone (arm64 or x86_64)" in run_text)
check("inside preflight amd64 + 32-bit rejected",
      'need amd64' in INSIDE.read_text()
      and "OpenCode needs a 64-bit phone" in INSIDE.read_text())
check("oc run-mode fixed", "auto|run|update" in run_text)
# v2.3.0: public-IP/Tor system removed fully. Only legacy cleanup
# (rm of old state files, removed-key list) may mention the old names.
both = run_text + inside_text
check("no NEWNYM / Tor control", "NEWNYM" not in both and "9050" not in both
      and "socks5" not in both.lower())
check("no IP providers", not re.search(
      r"ipapi|ipwho|ipify|checkip|ifconfig\.me|icanhazip", both, re.I))
check("no proxy.env generation", not re.search(
      r"export (http_proxy|https_proxy|all_proxy)=", both)
      and "setup_new_ip" not in both and "valid_ipv4" not in both)
check("proxy env unset (direct)", "unset http_proxy" in run_text
      and "unset http_proxy" in inside_text)
check("direct connection UI", "direct connection" in run_text)
check("stage renamed Termux packages", '"Termux packages"' in run_text)
check("old stage label still maps", '"Termux packages + Tor"' in run_text)
check("removed commands card", 'MODE="removed"' in run_text
      and "was removed in v2.3.0" in run_text)
# v2.5.0 auto-pair: managed service + fresh pair code -> WebView;
# fallback serve + ?password=; TUI via cli.
check("stage renamed Official OpenCode Web", '"Official OpenCode Web (latest)"' in run_text)
check("old CLI stage label still maps to idx 4",
      '"Official OpenCode Web (latest)"|"Official OpenCode CLI (latest)") echo 4' in run_text)
check("managed service configured (port/hostname/password)",
      '"$BIN" service set port "$WEB_PORT"' in inside_text
      and '"$BIN" service set hostname "$WEB_HOST"' in inside_text
      and '"$BIN" service set password "$WEB_PASSWORD"' in inside_text
      and '"$BIN" service start' in inside_text
      and "web_service_configure" in inside_text)
check("auto-pair publishes #pair=CODE url 0600, never logged",
      "web_mint_pair_code" in inside_text
      and "/api/pair" in inside_text
      and "/auth/connect/" in inside_text
      and "printf '%s/#pair=%s\\n' \"$WEB_URL\" \"$code\"" in inside_text
      and 'atomic_write "$STATE/web-pair-url"' in inside_text
      and 'chmod 600 "$STATE/web-pair-url"' in inside_text
      and not re.search(r"(ui_row|ui_kv|log |echo )[^\n]*\$code", inside_text)
      and not re.search(r"(ui_row|ui_kv|log )[^\n]*web-pair-url", inside_text))
check("pair published before web-ready (auth=pair)",
      inside_text.index("web_pair_publish || return 1")
      < inside_text.index('echo "auth=pair"')
      and "web_publish_ready" in inside_text)
check("fallback service + ?password= (old binary, no pair API)",
      "web_service_fallback" in inside_text
      and "printf '%s/?password=%s\\n' \"$WEB_URL\" \"$WEB_PASSWORD\"" in inside_text
      and '"$BIN" serve --hostname "$WEB_HOST" --port "$WEB_PORT"' in inside_text)
check("web-pair-url excluded from vault/backup/export",
      "--exclude='home/.opencode-apk/web-pair-url'" in run_text
      and "--exclude='*/web-pair-url'" in run_text
      and run_text.count("web-pair-url") >= 5
      and "'*/web-pair-url'" in inside_text)
check("web bind localhost only 127.0.0.1:4096",
      'WEB_HOST="127.0.0.1"' in inside_text
      and 'WEB_PORT="${OPENCODE_WEB_PORT:-4096}"' in inside_text
      and 'WEB_URL="http://127.0.0.1:$WEB_PORT"' in inside_text
      and "0.0.0.0" not in both)
check("no non-localhost serve hostname",
      not re.search(r'"\$BIN" serve --hostname (?!"\$WEB_HOST"|127\.0\.0\.1)', inside_text))
check("web-url written", 'atomic_echo "$WEB_URL" "$STATE/web-url"' in inside_text)
check("web-ready published after pair/health", '"$STATE/web-ready"' in inside_text
      and "web_publish_ready" in inside_text and "web_health_full" in inside_text
      and "web_canary" in inside_text)
check("web-password generated 0600, env-passed not argv",
      '"$STATE/web-password"' in inside_text and 'chmod 600 "$f"' in inside_text
      and "OPENCODE_SERVER_PASSWORD=" in inside_text
      and not re.search(r'"\$BIN" serve[^\n]*password', inside_text, re.I))
check("web-password excluded from vault/backup/export",
      "--exclude='home/.opencode-apk/web-password'" in run_text
      and "--exclude='*/web-password'" in run_text
      and run_text.count("web-password") >= 5
      and "'*/web-password'" in inside_text)
check("web-ready/web-url excluded from vault snapshot",
      "--exclude='home/.opencode-apk/web-ready'" in run_text
      and "--exclude='home/.opencode-apk/web-url'" in run_text)
check("default launch is web watchdog", "web_serve_watchdog" in inside_text
      and 'web) MODE="run"' in inside_text)
check("cli mode preserved (oc cli = TUI)",
      "cli|opencode-cli) MODE=\"run\"; CLI_MODE=1" in inside_text
      and 'if [ "$CLI_MODE" = "1" ]; then exec "$BIN" "$@"' in inside_text
      and "oc cli [args]" in run_text)
check("update-check throttle", "latest-version-cache" in inside_text)
check("installer hash log", "installer-hashes.log" in inside_text)

# v2.6.0: foreground serve in project + API pair + canary + repair.
java_text = (ROOT / "termux-app/app/src/main/java/com/termux/app/TermuxActivity.java").read_text()
check("foreground serve keeps project cwd (no daemon cwd bug)",
      'exec "$BIN" serve --hostname "$WEB_HOST" --port "$WEB_PORT"' in inside_text
      and '"$BIN" service stop' in inside_text)
check("canary redeems pair + first reads + location==project",
      "web_canary" in inside_text and "/auth/connect/$code" in inside_text
      and "/api/project" in inside_text and "/api/location" in inside_text
      and "directory" in inside_text and "$PROJECT" in inside_text)
check("repair channel pair/restart, rate limited, enum only",
      "web_repair_poll" in inside_text and "web-repair-request" in inside_text
      and "web-repair-request" in java_text and "requestWebRepair" in java_text)
check("pair refresh before 5-min expiry + health hysteresis",
      "last_pair_at" in inside_text and "240" in inside_text
      and "health_fails" in inside_text and "gen=$WEB_GEN" in inside_text)
check("service.json excluded from vault/backup/export/restore",
      run_text.count("service.json") >= 4 and "'*/service.json'" in inside_text)
check("opencode-web command status/restart/pair/logs",
      "web_cmd" in run_text and "opencode-web" in run_text
      and "web_status_cmd" in inside_text and "web_logs_cmd" in inside_text)
check("DOM probe rejects no-server/connect pages (screenshot bug)",
      "No OpenCode server found" in java_text
      and "Connect to a server" in java_text
      and "load mobile navigation" in java_text
      and "serve --service" in java_text
      and "opencode-rune.signin" in java_text)
check("no fail-open reveal on unknown DOM",
      "onWebBadPageSeen" in java_text and "'unknown'" in java_text
      and "mWebGoodProbes >= 2" in java_text)
check("continuous monitor after reveal",
      "mWebMonitorRunnable" in java_text and "scheduleWebMonitor" in java_text)
check("origin pinned + auth only to 127.0.0.1",
      'uri.getPort() == 4096' in java_text
      and '"127.0.0.1".equals(host)' in java_text)
check("loading pure black full-width Geist/Newsreader",
      "0xFF000000" in java_text and "0xFF0C0C0C" not in java_text
      and "fonts/Geist-Medium.ttf" in java_text
      and "fonts/Newsreader-Medium.ttf" in java_text
      and "MATCH_PARENT" in java_text)
check("fresh pair never reloads confirmed page",
      "mWebPageReady" in java_text
      and "ignore pair refreshes" in java_text)
check("installer alt-screen re-enter + plain mode + stage labels",
      "ui_stage_label" in run_text and "Re-enter the alternate screen" in run_text
      and "Plain mode: no escapes" in run_text)
check("no violet/cyan palette left",
      "167;139;250" not in both and "103;232;249" not in both
      and "#a78bfa" not in both)
check("H1: fresh pair never reloads in-flight boot; unknown deadline 75s",
      "mWebLoadInFlight && !loadStuck" in java_text
      and "> 75000" in java_text and "> 25000" not in java_text)
check("H2: fallback pair repair never restarts healthy server",
      "web_repair_poll fallback" in inside_text
      and "web_fallback_publish_pair repair" in inside_text
      and "not restarting" in inside_text)
check("M1: monitor re-covers on repeated unknown/connect endpoint",
      "mWebMonitorUnknownProbes >= 3" in java_text
      and "monitor-unknown" in java_text)
check("M3/M4: paused guard + origin-bound probe token",
      "mWebPaused" in java_text and "127.0.0.1:4096')<0" in java_text)


check("v2.6.1 pair load forces document reload (boot nonce)",
      "boot=" in java_text and "fragment-only" in java_text)
check("v2.6.1 upgrade clears HTTP cache once, keeps localStorage",
      "app_version_code" in java_text and "clearCache(true)" in java_text)

shutil.rmtree(tmp, ignore_errors=True)
print(f"\n{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)

