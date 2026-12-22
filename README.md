<p align="center">
  <img src="assets/banner.svg" alt="OpenCode for Android" width="100%">
</p>

<h1 align="center">OpenCode for Android</h1>

<p align="center">
  The real OpenCode, running on your phone. Not a remote. Not a wrapper
  around somebody else's server. The agent lives on the device.
</p>

<p align="center">
  <img alt="Version" src="https://img.shields.io/badge/version-2.7.0-white">
  <img alt="Platform" src="https://img.shields.io/badge/Android-arm64-black">
  <img alt="License" src="https://img.shields.io/badge/license-GPLv3-black">
</p>

---

I wanted to code from my phone. Not "view code" from my phone — actually
run an agent, in a real project folder, with a real shell under it.

So this is a fork of Termux that opens straight into OpenCode Web.
First launch installs Debian (via PRoot) and the official OpenCode
binary, pairs the app with the local server by itself, and that's it.
Every launch after that just opens your workspace in `~/opencodefiles`.

No account. No cloud. The server binds `127.0.0.1:4096` and nothing
else can reach it.

## Install

Grab the APK, install it, open it. Keep the app in the foreground for
the first install — it downloads Debian and OpenCode, and Android
likes killing things in the background.

```text
1. Install OpenCode-v2.7.0-arm64.apk
2. Open the app, let the one-time setup finish
3. You're in. Pairing is automatic.
```

64-bit only: arm64 for almost every phone since ~2017, x86_64 for
emulators and Chromebooks, or the universal APK that carries both.
Android 5.0+. Built and tested on a Galaxy S21 FE, so that's the
phone I can honestly vouch for. 32-bit phones can't run it — OpenCode
itself has no 32-bit build.

## Why pairing used to break (and doesn't anymore)

This part took the longest, so I'll tell it straight.

OpenCode pair codes work once, expire in 5 minutes, and die when the
server restarts. The old version of this app published one code at
startup and then just health-checked the server. If that code got
consumed, expired during a slow first boot, or died in a restart, the
app sat on "No OpenCode server found" forever — while the backend
insisted everything was fine.

Worse, the app's "is the real UI showing?" check only rejected one
exact string. The error page didn't contain it, so the error page
counted as success. The loading screen lifted, right onto the error.

Both are fixed now, and the fixes are boring on purpose:

- Pair codes are minted through the API and refreshed every 4 minutes.
- Before the app is told "ready", the backend proves the whole flow:
  mint a code, redeem it, run the same first reads the web UI runs,
  and check the server is actually in `~/opencodefiles`.
- The app only reveals the UI on positive proof — a stored sign-in
  token for this exact origin plus the real app shell on screen.
  Unknown never counts as success.
- If the page degrades later, the app covers it and asks the backend
  for a fresh pair or a restart. Bounded retries, then a real Retry
  button. No infinite spinner.

## How it works

```mermaid
flowchart LR
    A[Open app] --> B[run.sh launcher]
    B --> C[Debian via PRoot]
    C --> D[opencode serve<br/>127.0.0.1:4096]
    D --> E[Pair code via API]
    E --> F[WebView opens<br/>OpenCode Web]
```

- `run.sh` is the host side: installer, vault backups, repair,
  the `oc` and `opencode-*` commands.
- `inside.sh` is the Debian side: tools, OpenCode updates, and the
  web watchdog that keeps the server paired and alive.
- The Android side is mostly stock Termux. The changes that matter
  are in `TermuxActivity.java` (WebView + loading screen) and
  `OpenCodeSetup.java` (script extraction, wrappers).

The terminal is still there if you want it. `oc cli` opens the TUI.
But the default is the web UI, full screen, pure black.

## Commands worth knowing

| Command | What it does |
|---|---|
| `oc` | Open OpenCode Web |
| `oc cli` | Open the terminal UI instead |
| `opencode-web status` | Is the local server up, paired, healthy? |
| `opencode-web restart` | Restart it |
| `opencode-web logs` | Show the web backend log |
| `opencode-status` | Full status: Debian, tools, project, backup |
| `opencode-repair` | Deep self-repair when something's off |
| `opencode-backup` | Snapshot to the hidden vault on shared storage |

## Building

The APK is built surgically on a known-good base — only whitelisted
entries change, resource IDs never move. That sounds paranoid until
you've shipped a build that crashes on open because a relink shifted
every `resources.arsc` ID. I have. There's a gate for that now.

```bash
./build_classes7.sh dist/classes7.dex
python3 build_v222.py --classes7 dist/classes7.dex \
  --classes8 dist/classes8-touch.dex --strict-assets \
  --out dist/OpenCode-v2.7.0-arm64.apk
```

Heads up: binary assets aren't in this repo. The Termux bootstrap zip,
the subsetted Geist/Newsreader fonts, and the PNG icons live in the
APK, not in git. You'll need those from a release APK or from
upstream Termux to reproduce a byte-identical build. The source of
everything I wrote is here.

## Tests

Real numbers, from the v2.6.1 build:

- Unit checks: **93/93**
- Fresh-install simulation (real scripts, stubbed externals): **40/40**
- APK gates (structure, R-IDs, cert, label, assets): **88/88**
- Real-binary end-to-end against official OpenCode: **12/12** —
  pair, redeem, kill the server, watch it come back paired.

```bash
python3 tests/run_tests.py
python3 tests/e2e_install_sim.py
python3 tests/real_binary_e2e.py   # needs the official binary cached
```

## Honest limits

- First install needs internet and a few minutes. After that it's
  local, but model providers still need network, obviously.
- Android may kill the server in the background if battery settings
  are aggressive. Set the app to Unrestricted if that bites you.
- The web password and pair codes never leave the device, and they're
  excluded from backups. The vault snapshot on shared storage is
  plaintext though — don't put provider keys in your project if that
  bothers you. It should bother you a little.

## Credit

Built on [Termux](https://github.com/termux/termux-app) (GPLv3) and
[OpenCode](https://opencode.ai). The loading screen uses Geist and
Newsreader, both open fonts. I asked for a Claude-style font; theirs
is proprietary, so this is the closest honest version.
