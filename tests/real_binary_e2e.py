#!/usr/bin/env python3
"""Real-binary E2E for the v2.6.0 web backend.

Runs the REAL inside.sh watchdog against the REAL official OpenCode
binary (cached at .oc-test/opencode, or $OPENCODE_TEST_BIN) in an
isolated HOME on a test port. This is the test that would have caught
the v2.5.0 device bug: pair codes are one-time + 300s expiry, so the
published code must redeem, a consumed code must be replaced on repair
request, and a killed server must come back with a fresh pair.

Usage: python3 tests/real_binary_e2e.py
Exit 0 = all checks passed. Skips (exit 0, prints SKIP) if no binary.
"""
import base64
import json
import os
import pathlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
BIN = pathlib.Path(os.environ.get("OPENCODE_TEST_BIN", ROOT / ".oc-test/opencode"))
INSIDE = ROOT / "termux-app/app/src/main/assets/opencode/inside.sh"
PORT = int(os.environ.get("OPENCODE_TEST_PORT", "15197"))
BASE = f"http://127.0.0.1:{PORT}"

RESULTS = []


def check(name, ok, detail=""):
    RESULTS.append((name, bool(ok)))
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  [{detail}]" if detail and not ok else ""))


def http(path, user=None, password=None, method="GET"):
    req = urllib.request.Request(BASE + path, method=method)
    if user is not None:
        tok = base64.b64encode(f"{user}:{password}".encode()).decode()
        req.add_header("Authorization", f"Basic {tok}")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as e:  # noqa: BLE001
        return 0, str(e)


def wait_for(fn, timeout=60):
    end = time.time() + timeout
    while time.time() < end:
        v = fn()
        if v:
            return v
        time.sleep(0.5)
    return None


def main():
    if not BIN.exists():
        print(f"SKIP real-binary e2e: no binary at {BIN}")
        return 0
    home = pathlib.Path(tempfile.mkdtemp(prefix="oc-real-e2e-"))
    state = home / ".opencode-apk"
    project = home / "opencodefiles"
    (home / ".opencode/bin").mkdir(parents=True)
    state.mkdir(parents=True)
    project.mkdir(parents=True)
    os.symlink(BIN, home / ".opencode/bin/opencode")
    shutil.copy(INSIDE, state / "inside.sh")
    env = dict(os.environ, HOME=str(home), OPENCODE_INSIDE_HOME=str(home),
               OPENCODE_WEB_PORT=str(PORT),
               TERM="xterm-256color")
    proc = subprocess.Popen(
        ["bash", str(state / "inside.sh"), "web-serve"],
        env=env, cwd=str(project), start_new_session=True,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        ready = wait_for(lambda: (state / "web-ready").exists()
                         and (state / "web-ready").read_text())
        check("web-ready published (gen/auth/version)",
              ready and "gen=" in ready and "auth=pair" in ready
              and "version=" in ready, f"ready={ready!r}")
        pair_file = state / "web-pair-url"
        pair_url = pair_file.read_text().strip() if pair_file.exists() else ""
        code = pair_url.split("#pair=")[-1] if "#pair=" in pair_url else ""
        check("pair url published 0600 with code",
              len(code) >= 16 and (pair_file.stat().st_mode & 0o777) == 0o600,
              f"url={pair_url!r}")
        status, body = http(f"/auth/connect/{code}")
        token = ""
        try:
            token = json.loads(body).get("token", "")
        except Exception:  # noqa: BLE001
            pass
        check("published pair code redeems for a token",
              status == 200 and bool(token), f"status={status}")
        status, _ = http("/api/project", "opencode", token)
        check("token passes first read /api/project", status == 200, f"status={status}")
        status, body = http("/api/location", "opencode", token)
        loc = ""
        try:
            loc = json.loads(body).get("directory", "")
        except Exception:  # noqa: BLE001
            pass
        check("server cwd is the project (no daemon $HOME bug)",
              status == 200 and loc == str(project), f"loc={loc!r}")
        status, _ = http(f"/auth/connect/{code}")
        check("pair code is one-time (second redeem rejected)",
              status != 200, f"status={status}")
        status, _ = http("/api/info", "opencode", "wrong-password")
        check("wrong password rejected on /api/info", status == 401, f"status={status}")
        status, body = http("/")
        check("SPA shell served (boot.js + shell-skeleton)",
              status == 200 and "boot.js" in body and "shell-skeleton" in body)
        gen_before = ready.split("gen=")[-1].split()[0] if ready else "?"
        (state / "web-repair-request").write_text("pair\n")
        ready2 = wait_for(lambda: (state / "web-ready").exists()
                          and "reason=repair" in (state / "web-ready").read_text()
                          and (state / "web-ready").read_text())
        code2 = pair_file.read_text().strip().split("#pair=")[-1] \
            if pair_file.exists() else ""
        status, body = http(f"/auth/connect/{code2}") if code2 else (0, "")
        check("repair request republishes a fresh redeemable pair",
              bool(ready2) and code2 != code and status == 200,
              f"gen {gen_before}->? status={status}")
        pw = (state / "web-password").read_text().strip() \
            if (state / "web-password").exists() else ""
        log = (state / "web.log").read_text(errors="replace") \
            if (state / "web.log").exists() else ""
        check("web.log secret-free (no password, no pair codes)",
              bool(pw) and pw not in log and code not in log and code2 not in log)
        # Kill the server child: watchdog must restart + republish.
        pid_file = state / "web-server.pid"
        if pid_file.exists():
            try:
                os.kill(int(pid_file.read_text().strip()), signal.SIGKILL)
            except Exception:  # noqa: BLE001
                pass
            gen2 = ready2.split("gen=")[-1].split()[0] if ready2 else "?"
            ready3 = wait_for(
                lambda: (state / "web-ready").exists()
                and (state / "web-ready").read_text().split("gen=")[-1].split()[0] != gen2
                and (state / "web-ready").read_text(), timeout=90)
            code3 = pair_file.read_text().strip().split("#pair=")[-1] \
                if pair_file.exists() else ""
            status, _ = http(f"/auth/connect/{code3}") if code3 else (0, "")
            check("killed server restarts with fresh redeemable pair",
                  bool(ready3) and status == 200, f"status={status}")
        else:
            check("killed server restarts with fresh redeemable pair", False,
                  "no web-server.pid")
    finally:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
            proc.wait(timeout=15)
        except Exception:  # noqa: BLE001
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except Exception:  # noqa: BLE001
                pass
        check("clean shutdown removes web-ready",
              not (state / "web-ready").exists())
        if any(not ok for _, ok in RESULTS):
            for name in ("web.log", "web-server.log"):
                f = state / name
                if f.exists():
                    print(f"--- {name} tail ---")
                    print("\n".join(f.read_text(errors="replace").splitlines()[-15:]))
            print(f"sandbox kept: {home}")
        else:
            shutil.rmtree(home, ignore_errors=True)
    failed = [n for n, ok in RESULTS if not ok]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} real-binary checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
