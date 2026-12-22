#!/usr/bin/env python3
import os, re, subprocess, sys, pathlib

ROOT = pathlib.Path.home() / "workspace/opencode-apk"
REPO = ROOT / "local-repo"
PROJECT = ROOT / "termux-app"
REPOS = [
    "https://dl.google.com/dl/android/maven2",
    "https://repo.maven.apache.org/maven2",
    "https://jitpack.io",
]
ENV = dict(os.environ)
ENV.update(
    JAVA_HOME=str(ROOT / "toolchain/jdk"),
    ANDROID_HOME=str(ROOT / "toolchain/android-sdk"),
    ANDROID_SDK_ROOT=str(ROOT / "toolchain/android-sdk"),
    GRADLE_USER_HOME=str(ROOT / ".gradle"),
    GRADLE_OPTS="-Xmx2048M -Djava.net.preferIPv4Stack=true "
                "-Djavax.net.ssl.trustStore=/home/hatch/workspace/opencode-apk/truststore.jks "
                "-Djavax.net.ssl.trustStorePassword=changeit",
)
GRADLE = str(ROOT / "toolchain/gradle-9.2.1/bin/gradle")

def fetch(gav):
    g, a, v = gav.split(":")
    path = f"{g.replace('.', '/')}/{a}/{v}"
    dest = REPO / path
    dest.mkdir(parents=True, exist_ok=True)
    got = []
    for ext in ("pom", "module", "jar", "aar"):
        fn = f"{a}-{v}.{ext}"
        if (dest / fn).exists() and (dest / fn).stat().st_size > 0:
            got.append(ext); continue
        for repo in REPOS:
            r = subprocess.run(["curl", "-fsSL", "--max-time", "120",
                                "-o", str(dest / fn), f"{repo}/{path}/{fn}"],
                               capture_output=True)
            if r.returncode == 0 and (dest / fn).stat().st_size > 0:
                got.append(ext); break
            (dest / fn).unlink(missing_ok=True)
    print(f"fetch {gav}: {got}", flush=True)
    return bool(got)

# Seed known roots so first iterations are faster
for gav in ["com.android.tools.build:gradle:8.13.2"]:
    fetch(gav)

seen_failures = {}
for i in range(1, 401):
    r = subprocess.run([GRADLE, "--daemon", "--offline", "--refresh-dependencies", ":app:assembleDebug"],
                       cwd=PROJECT, env=ENV, capture_output=True, text=True)
    out = r.stdout + r.stderr
    if r.returncode == 0:
        print(out[-3000:])
        print("BUILD SUCCESS after", i, "iterations")
        sys.exit(0)
    gavs = set()
    for pat in (r"Could not resolve ([\w.\-]+:[\w.\-]+:[\w.\-+]+)",
                r"Could not find ([\w.\-]+:[\w.\-]+:[\w.\-+]+)",
                r"No cached version of ([\w.\-]+:[\w.\-]+:[\w.\-+]+)",
                r"Failed to resolve: ([\w.\-]+:[\w.\-]+:[\w.\-+]+)"):
        gavs.update(re.findall(pat, out))
    # Filter out project deps / weird
    gavs = {g.rstrip('.') for g in gavs if not g.startswith(":")}
    print(f"--- iteration {i}: rc={r.returncode} missing={sorted(gavs)}", flush=True)
    if not gavs:
        # Exact missing files in local repo (classifier jars etc.)
        files = sorted(set(re.findall(r"file:/home/hatch/workspace/opencode-apk/local-repo/(\S+)", out)))
        fetched = False
        for rel in files:
            dest = REPO / rel
            if dest.exists():
                continue
            dest.parent.mkdir(parents=True, exist_ok=True)
            for repo in REPOS:
                r = subprocess.run(["curl","-fsSL","--max-time","120","-o",str(dest),f"{repo}/{rel}"],capture_output=True)
                if r.returncode == 0 and dest.exists() and dest.stat().st_size > 0:
                    print("fetch file", rel, flush=True); fetched = True; break
                dest.unlink(missing_ok=True)
        if fetched:
            continue
        print(out[-6000:])
        print("No parseable missing artifact; stopping.")
        sys.exit(2)
    progress = False
    for gav in sorted(gavs):
        before = seen_failures.get(gav, 0)
        seen_failures[gav] = before + 1
        if before >= 3:
            print("repeated failure for", gav)
            continue
        if fetch(gav):
            progress = True
    if not progress:
        print(out[-6000:])
        print("No progress; stopping.")
        sys.exit(3)
print("iteration limit")
sys.exit(4)
