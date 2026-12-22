# 10 — Independent product review: OpenCode APK v2.6.0

Reviewer: subagent 10/10 (product). Read-only review of v2.5.0 tree
(`run.sh` 3,779 lines, `inside.sh` 2,607, `TermuxActivity.java` 2,536,
README/MASTER, tests) + the two device screenshots from 2026-12-23 01:08.
No code was edited.

**Verdict in one line:** the backend engineering is genuinely strong
(locks, atomic writes, vault, resume, rollback) but the *product surface*
still reads like a well-built prototype: three different names, a stock
Android spinner, clipped loading text, an error page the app promised
never to show, and "reopen the app" as the answer to everything. v2.6.0
should be the release where the surface finally matches the backend.

---

## 0. The screenshot bug, product-level root cause

Screenshot 2 shows the SPA's **"No OpenCode server found / Start
OpenCode Desktop, or run: `opencode serve --service`"** page plus a
"Couldn't load mobile navigation" toast — fully revealed, tappable
Retry button and all. The app's own contract (TermuxActivity.java
:251–270, :1812) is that this page is *never* shown.

Why it leaked, from the code: the DOM gate at TermuxActivity.java
:1866–1870 only treats a page as the connect page if `innerText`
contains the exact string **`Connect to a server`**. The current
OpenCode Web build instead renders **"No OpenCode server found"**.
That text is non-empty and doesn't match, so the check returns `'ok'`,
`onWebPageConfirmed()` lifts the overlay, and the user is dumped on a
dead-end page telling them to run a desktop command on their phone.
This is a brittle-string-match failure: the gate enumerates one known
bad string instead of positively verifying the real app shell.

Second, independent hole: after reveal there is **no continuous health
watch**. `pollOpenCodeWeb()` (:1599) reacts to `web-ready` mtime, but
once `mWebPageReady` is true nothing re-covers the WebView if the
server dies mid-session — the SPA's own error UI (exactly screenshot 2,
including the mobile-nav toast) becomes the app's error UI. Whether
screenshot 2 is the leak or a mid-session death, both paths must close.

Screenshot 1 shows the loading overlay with text clipped mid-word —
"Pairi" / "Conne" — i.e. "Pairing automatically…" /
"Connecting this app to your local OpenCode server" cut off at the
same x. The loading box is `WRAP_CONTENT` with unconstrained
TextViews (TermuxActivity.java :1533–1560) and the text is swapped
after layout via `showWebLoading()` (:1786). Whatever the exact
measure/layout cause, a first-party loading screen clipping its own
headline is the single most "vibe-coded" artifact in the product.
Fix structurally: full-width padded container, centered text,
`MATCH_PARENT` width, verified at large font scale — not a tweak.

Also note: if pairing never succeeds, the user waits forever.
`mWebAwaitingPair` gets exactly one root retry after 45s (:1668) and
then silence — no timeout state, no Retry button, no "view logs", no
escape to terminal. An infinite spinner with clipped text is the
current failure UX. That must become a designed state (§3, §4).

---

## 1. Honest critique — where it feels vibe-coded

### 1.1 Naming: three products in one app
- Launcher label: **"OpenCode CLI"** (`res/values/strings.xml:5`,
  `TERMUX_APP_NAME`), yet the CLI/TUI is no longer the product —
  WebView is. The name describes the thing the user explicitly
  replaced in v2.4.0.
- In-app brand: **"OpenCode Web"** (run.sh banner :542, dashboard
  :786, inside.sh headers :2158/:2210, help :2970). "Web" is an
  implementation detail, not a product name; no user says "open my
  Web."
- Docs/repo: **"OpenCode CLI APK"** (README title), vault path
  `/sdcard/.opencode-cli`, state dir `~/.opencode-apk`, commands
  `opencode-*`. Paths can stay (data safety); user-visible names
  cannot keep disagreeing.
- Leftover Termux identity everywhere a user can trip over it:
  installer stage **"Termux packages"** (run.sh :1938), strings.xml
  still carries Termux:API/Boot/Float/Styling/Tasker/Widget entities
  (:6–11) and TermuxService error strings (:110–134), doctor tells
  the user "Settings > Apps > **OpenCode CLI**" (run.sh :2643) —
  which breaks the moment the label changes unless updated together.

### 1.2 Visual system: four palettes, none of them "pure black"
- Java overlay: `0xFF0C0C0C` background, `0xFFEEEEEE` text,
  `0xFF8E8E93` subtext (:1458, :1523, :1534, :1545, :1552) — close
  to black but not black, and the greys are iOS system greys, not a
  chosen scale.
- Extra-keys bar: `0xFF101014` (:1146) — a third near-black.
- Shell UI: violet accent `167;139;250` + green/amber/red/**cyan**
  (run.sh :625–628, inside.sh :202–207). Violet-on-black with a
  gradient shimmer bar (run.sh :751) is the default "AI made this
  CLI" look. The user asked for Vercel: black, white, one grey
  scale, restraint. Currently the installer, loading screen, and
  OpenCode Web itself look like three different products.
- The two shell UIs have already drifted: dim grey is
  `140;140;152` in run.sh (:625) but `113;113;122` in inside.sh
  (:203); `ui_*` helpers are duplicated wholesale in both files
  (run.sh :606–970, inside.sh :212–287) with different signatures
  (`ui_row <icon> <text>` vs `ui_row <ok|warn|err> <text>`). Every
  copy/color fix must be made twice, so it won't be.
- Stock `ProgressBar` spinner (:1539) with default Android styling,
  no brand mark, no wordmark, no version, no progress semantics.
  This is the screen the user sees *every launch*.

### 1.3 Copy: engineer-voice, leftover eras, no single voice
- "Pairing automatically…" / "Connecting this app to your local
  OpenCode server" (:1661) — exposes mechanism (pairing, local
  server) the user never asked to know about. Same for "Local
  OpenCode server is starting in the background" (:1551).
- Tor/IP-era reassurance still printed on every banner and success
  screen: "· direct connection" (run.sh :542, :849), status/doctor
  rows `connection: direct` (:2627, :2672), inside_status
  `Network: direct` (inside.sh :2172). The IP system was removed in
  v2.3.0; still announcing its absence is a scar, not a feature.
  Same category: "Removed in v2.3.0 (ignored): TOR_ENABLED …"
  printed by `opencode-config` (run.sh :3010) and the removed-
  commands card for `new-ip` etc. (:450, :3603). Keep the guards,
  drop the announcements after one release — it's been three.
- "Hidden vault" (28 mentions across both scripts) is jargon that
  sounds like malware. Users understand "backup". "Storage + hidden
  vault", "Hidden vault snapshot" as installer stages (:1938–1940)
  tell a first-time user nothing.
- "Official" repeated as a crutch: "Official OpenCode Web
  (latest)", "official web UI", "Official release · Debian"
  (inside.sh :2248). Once is provenance; five times is insecurity.
- Error copy is one template with the nouns swapped: "Reopen the
  app — setup resumes" / "Reopen the app to repair" appears in
  ~15 error cards (inside.sh :902, :955, :1157, :1886, :1900,
  :2235, :2240, :2316, :2404, :2443–2590). Sometimes true, never
  actionable *in the moment*, and it trains the user that the app
  can't fix itself — the opposite of the backend's actual strength.
- Raw internals leak into the installer substatus: `ui_substatus()`
  (run.sh :851) greps install.log for `Get:|Unpacking|Setting up|
  Hit:` and shows apt lines verbatim. One apt line on screen undoes
  the whole dashboard. Map to human labels or show nothing.
- Doctor mixes design systems: `ui_kv` rows interleaved with raw
  `echo "Android SDK: …"`, `echo "config: …"`, `echo "battery: …"`
  (run.sh :2613–2644). Status card (:2662) doesn't show the things
  a daily user checks (web state, OpenCode version, last backup
  age) while doctor shows SDK level. The two cards were clearly
  written at different times and never reconciled.
- Ellipsis inconsistency: Java uses `…` (and `\u2026` escapes in
  some call sites, literal in others — :1544 vs :1624), shell uses
  `...` (run.sh :556) and `·` separators inconsistently.
- README is stale at v2.2.2 (title, versionCode 2202) while the app
  is v2.5.0; MASTER.md still describes the v2.2.2 mission. Anyone
  (including future-us) reading the repo gets a wrong mental model.
  `build_v222.py` as the permanent build script name is the same
  smell in code form.

### 1.4 Dead / vestigial surface
- `banner()` still says "tmux session" (run.sh :543) — mechanism
  leakage on the shell path.
- `ui_card()` is an alias for `ui_title()` (:645); `showWebLoading
  (String)` single-arg overload (:1782) — check callers; dead
  overloads invite drift.
- Help lists 18 commands (run.sh :2967) with no grouping
  (daily / backup / repair), and inside.sh has a *different* help
  (:2208) with different command names for the same actions
  (`run/oc/cli/shell` vs `opencode/oc cli/linux`). Two dialects.
- Tests assert on copy strings (`"◆ OpenCode · Commands"`,
  run_tests.py :110) — so copy improvements break tests, which is
  exactly how copy fossilizes. Assert on structure/keys, not prose.

### 1.5 What is *not* vibe-coded (keep, say so in release notes)
Install daemon + resume, per-stage vault checkpoints, mirror racing,
secret-excluding backups, update rollback, PID-identity locks,
fail-closed checksums. The critique is surface-only; §4 forbids
regressing any of it.

---

## 2. Missing backend features a daily user needs (ranked)

Ranked by "how often will Arsham hit this in a week of real use",
not by implementation ease. Items 1–3 are v2.6.0 must-haves because
they are the difference between the screenshot bug being a 10-second
hiccup vs a dead app.

1. **Web server control + truthful health state.**
   `opencode-web status|restart|logs` (host command + inside mode),
   and a heartbeat the Java side can trust: watchdog writes
   `web-state` (starting/healthy/degraded/dead + since + last error)
   instead of Java inferring from `web-ready` mtime alone. Java
   re-covers the WebView with the loading/error state when health
   is lost mid-session, and offers **Retry** / **Restart server**
   buttons after a bounded wait (see copy deck). Today the only
   recovery verb is "reopen the app" and hope.
2. **Positive app-shell verification + connect-page denylist.**
   Reveal only when the SPA shell is positively identified (known
   app DOM markers / successful authenticated API probe from Java or
   script side), and treat *any* of {"Connect to a server",
   "No OpenCode server found", "Couldn't load mobile navigation"}
   as not-ready. String denylist alone will break again on the next
   OpenCode release; positive ID is the durable fix, denylist is
   belt-and-braces.
3. **One-tap diagnostics bundle.** `opencode-diagnose` (+ button on
   the error state) producing a single redacted file in Downloads:
   app/OpenCode/Debian versions, web-state history, last N lines of
   backend/install/web logs, disk/battery, config keys (values of
   non-secret keys only), vault status. Secrets excluded with the
   same lists backups already use. This converts every future
   "it says error" screenshot into a debuggable artifact.
4. **Update safety the user can see.** Before applying an OpenCode
   update: record current version, verify new binary, auto-rollback
   (exists), and *report* it: "OpenCode updated 1.x → 1.y" /
   "Update failed, kept 1.x" on next launch + in status. Add
   `opencode-update --check` (report only) and a config to defer
   updates (`UPDATE_MODE=auto|notify|manual`). Silent mutation of
   the core binary is how "it worked yesterday" bugs are born.
5. **Backup status with ages, and restore preview.**
   Status card shows: last snapshot age + size, last project sync
   age, next scheduled snapshot, vault free space. `opencode-restore`
   gains `--dry-run` listing what would be overwritten and how old
   each side is, before touching anything. Backup exists; *trust*
   in backup is what's missing.
6. **Storage manager.** `opencode-disk` exists (run.sh :2990) but is
   a report, not a manager: add sizes for Debian rootfs, apt cache,
   node_modules per project, history archive, old backups; and
   `opencode-clean --dry-run` showing reclaimable MB before
   deleting. Low-disk is a top cause of weird failures on a phone.
7. **Launch-time self-report (quiet).** One line, only when
   something changed or is wrong: updated, repaired, backup overdue,
   disk low, server restarted N times. Stored in state.json
   (run.sh :2801 already writes it) and shown on the loading screen
   subline or first status — never a modal.
8. **Project switcher.** `~/opencodefiles` is hardcoded as the one
   project. Daily use eventually wants ≥2 (e.g. experiments vs
   real). Minimum viable: `opencode-project list|new|use <name>`
   with per-project git/vault sync reusing existing machinery, web
   server cwd follows selection. Bigger change — schedule after
   1–6, design state layout now so it isn't painted into a corner.
9. **Offline / provider-auth awareness.** Status shows whether the
   configured model provider is reachable and auth is present
   (presence only, never the secret), so "OpenCode opens but
   nothing answers" is diagnosable without digging. Cache with TTL;
   never block launch on it.
10. **Background truthfulness.** Notification should say what is
    actually running ("Server running · tap to open" vs
    "Setup paused — tap to resume") using web-state from item 1,
    instead of a generic Termux service notification. Also a
    deliberate "Stop server" action to save battery, with the app
    handling the stopped state gracefully on next open.

Explicitly **not** recommended now: in-app settings UI beyond the
error-state buttons (config commands suffice), multi-user, remote
access/LAN bind (security surface, contradicts localhost design),
replacing tmux/proot mechanisms that work.

---

## 3. Copy deck (exact strings)

Voice rules: short, calm, no mechanism words (pairing, server,
vault, tmux, Debian, Termux) on first-party screens; mechanism words
allowed in logs/diagnostics/help detail. Sentence case. One ellipsis
character `…`. No exclamation marks. Errors state what happened,
what the app already did, and the one next action.

### 3.1 App name & tagline
- **App name (launcher, notifications, settings): `OpenCode`**
  Rationale: drop "CLI" (wrong product) and "Web" (implementation).
  The user opens OpenCode; that's the whole brand. Package ID,
  data dirs, and command names stay unchanged for install-over
  safety — rename is label + copy only.
  Fallback if a distinct name is wanted: **`OpenCode Pocket`**,
  tagline unchanged. Do not ship a third invented name.
- **Tagline (installer header, about/version, store-style blurb):**
  `Your coding agent, on your phone.`
- Version line format: `OpenCode 2.6.0 · OpenCode engine <x.y.z>`
  (app version vs engine version, finally distinguishable).

### 3.2 Loading screen (every launch)
Animated headline cycles (crossfade/shimmer, §4) through the stage
actually in progress — never random filler:
| State | Headline | Subline |
|---|---|---|
| Process/boot | `Starting` | `Waking up your workspace` |
| Server starting | `Starting` | `Preparing the local engine` |
| Pairing/auth | `Connecting` | `Signing you in automatically` |
| Page loading | `Loading` | `Opening your workspace` |
| Slow (>8s in one state) | *(same headline)* | `Still working — this can take a moment after an update` |
| Very slow (>25s) | `Taking longer than usual` | `You can keep waiting, or restart the engine.` + buttons `Restart` / `View logs` |
| Failed | `Couldn't start` | `The engine didn't respond. Your files are safe.` + buttons `Try again` / `View logs` / `Open terminal` |
| Server died mid-session | `Reconnecting` | `The engine restarted. Picking up where you left off.` |

Notes: "engine" replaces "local OpenCode server"; "pairing" never
appears. Buttons appear only in slow/failed states — the happy path
is headline + subline + subtle animated mark, nothing tappable.

### 3.3 Installer (first run)
Header: `OpenCode` / `Your coding agent, on your phone.`
Intro line: `One-time setup. Everything stays on this phone.`
Stage display labels (decoupled from internal state keys — see §4):
1. `Preparing storage`
2. `Installing base system`
3. `Downloading Linux` *(substatus: `<done> of <total> MB · <speed> MB/s`)*
4. `Installing tools`
5. `Installing OpenCode`
6. `Creating your workspace`
7. `Saving a backup`
Progress footer: `<pct>% · about <n> min left` (omit ETA until
estimate is trustworthy; never show `0 min`).
Paused/offline: `Setup paused` / `No connection. Setup resumes
automatically when you're back online.`
Safe-to-leave: `You can leave the app. Setup continues in the
background.`
Success: `You're all set` / `Workspace ready in ~/opencodefiles ·
Backup saved` / button-equivalent line `Opening OpenCode…`
Failure: `Setup didn't finish` / `<stage> failed. Nothing was lost —
setup resumes from where it stopped.` / `Try again` ·
`View logs`

### 3.4 Errors & cards (shell + Java share these)
- Generic stage failure: `<Thing> didn't finish` /
  `Your files are safe. Try again, or run opencode-repair.`
- No network: `No connection` / `Check Wi-Fi or mobile data.
  Setup resumes automatically.`
- Low disk: `Not enough space` / `OpenCode needs about 1.2 GB free.
  Run opencode-disk to see what can be cleared.`
- Binary broken: `OpenCode needs repair` / `The installed copy
  isn't responding. Reopen the app and it will be fixed
  automatically.` *(only if auto-repair truly runs on open)*
- Update applied: `OpenCode updated` / `<old> → <new>`
- Update rolled back: `Update didn't take` / `Kept <old>, which
  works. It will retry later.`
- Backup overdue: `Backup is <n> days old` / `Run opencode-snapshot
  when you have a minute.`
- Removed command: `That command was retired` / `Connection is
  direct now. See opencode-help.` *(one release, then delete)*
- Unknown command/config key: keep current, it's fine.

### 3.5 Status / health card labels
`OpenCode` (engine version + update state) · `Engine` (running /
starting / stopped + uptime) · `Workspace` (path + size + git
changes) · `Backup` (age + size) · `Storage` (free of total) ·
`Battery` (only in health) · `App` (2.6.0). Delete `connection:
direct` and `Network: direct` rows everywhere.

### 3.6 Notification
Running: `OpenCode is running` / `Tap to open your workspace`
Setup: `Setting up OpenCode` / `<stage> · <pct>%`
Paused: `Setup paused` / `Tap to resume`

### 3.7 Typography & color tokens (for the integrator)
- Background `#000000` everywhere first-party (overlay, installer
  terminal bg where controllable, splash). Surface `#0A0A0A`,
  border `#1F1F1F`, text `#FAFAFA`, secondary `#A1A1A1`, faint
  `#666666`. Accent: white. Status colors only for status:
  ok `#4ADE80` sparingly, warn `#FBBF24`, error `#F87171` — and
  drop cyan + violet gradient entirely. (Vercel/Geist scale.)
- Font: do **not** bundle or claim Anthropic's proprietary Claude
  fonts. Bundle an OFL font with the same feel: **Geist Sans**
  (Vercel's, OFL) for loading/installer headlines, Geist Mono or
  JetBrains Mono for numbers/paths. Include the license file.
  Headline 20sp medium, subline 14sp regular, letter-spacing
  slightly tight on headline. Respect system font scale; layout
  must survive 1.3× without clipping (screenshot 1 regression test).

---

## 4. v2.6.0 scope checklist for the integrator

Rule zero: **every working mechanism stays working** — install
daemon/resume, stage checkpoints, vault snapshot/restore, mirror
racing/fallback, secret exclusions, update rollback, locks,
install-over with same cert + package + data. A prettier app that
loses data or breaks upgrade is a failed release regardless of UI.

### A. The bug (must)
- [ ] Connect/error page can never be revealed: positive app-shell
      verification + denylist incl. "No OpenCode server found" and
      "Couldn't load mobile navigation".
      *Accept:* simulated pages for each denylist string and for a
      blank/splash page never lift the overlay; real shell does;
      test added to the gate suite (not copy-string assertions).
- [ ] Mid-session server death re-covers WebView with
      `Reconnecting` state and recovers without user action when
      the engine returns; user work/session preserved as far as
      the SPA allows.
      *Accept:* kill engine while page open → overlay within ~5s,
      no SPA error page visible; restart → app returns.
- [ ] Bounded wait: slow state at >8s, actionable state at >25s
      with `Restart` / `View logs`; failed state with `Try again`
      / `View logs` / `Open terminal`. No infinite spinner anywhere.
      *Accept:* with engine forced dead, all three states appear on
      schedule and every button works.
- [ ] Loading text cannot clip: full-width padded layout, centered,
      survives 1.3× font scale, long sublines, rotation.
      *Accept:* screenshot at 1.3× font scale, portrait+landscape,
      text fully visible (screenshot-1 regression).

### B. Rename & identity (must)
- [ ] Label `OpenCode` (or approved fallback) in launcher,
      notification, settings, doctor instructions, installer,
      loading, help, README title. Package/data/commands unchanged.
      *Accept:* install-over v2.5.0 keeps data + session; grep for
      user-visible "OpenCode CLI"/"OpenCode Web" returns only
      internal paths/legacy aliases, each justified in the diff.
- [ ] README + MASTER updated to v2.6.0 reality (WebView product,
      current version, current build command).
      *Accept:* a new reader can build and describe the app from
      README alone; no v2.2.x instructions remain at top level.

### C. Visual system (must)
- [ ] Pure-black tokens (§3.7) applied to Java overlay, installer
      dashboard, shell cards; violet gradient + cyan removed;
      single grey scale; stock ProgressBar replaced by a designed
      animated mark + animated headline (crossfade/shimmer on the
      *actual* stage text, 60fps, respects reduced-motion /
      `UI_REDUCED_MOTION`).
      *Accept:* side-by-side screenshots installer/loading/app read
      as one product; animation pauses when overlay hidden (no
      battery burn); reduced-motion shows static text.
- [ ] Bundled OFL font (§3.7) on loading/installer surfaces with
      license file; no proprietary font, no "Claude font" claim in
      copy or commits.
      *Accept:* font renders on fresh install before Debian exists
      (it's in the APK, not downloaded); license present.
- [ ] Installer uses §3.3 labels/copy; display labels decoupled
      from state keys so resume across the rename works (today
      `install_stage_idx_of` keys on label strings, run.sh :1748 —
      keep old-label aliases for in-flight installs, as done for
      "Termux packages + Tor").
      *Accept:* kill app mid-install on v2.5.0 state, upgrade,
      resume completes; apt raw lines never reach the screen.
- [ ] Shell copy pass: §3.4/§3.5 applied, `direct connection` /
      `Network: direct` / removed-keys announcements deleted,
      doctor/status unified into one card design, help grouped
      (Daily / Backup / Repair) and consistent between run.sh and
      inside.sh.
      *Accept:* grep gates for banned strings pass; status shows
      engine state, engine version, backup age, storage.

### D. Backend additions (must: 1–3 from §2; should: 4–6)
- [ ] `opencode-web status|restart|logs` + watchdog `web-state`
      heartbeat consumed by Java and status/notification.
      *Accept:* restart from shell recovers a wedged engine without
      reopening the app; status matches reality in all four states.
- [ ] `opencode-diagnose` bundle (redacted, Downloads) + wired to
      error-state `View logs`/diagnostics action.
      *Accept:* bundle contains versions/logs/state; secret-scan
      gate passes on a bundle generated with secrets present.
- [ ] Update reporting + `opencode-update --check` (+ defer config
      if time). *Accept:* forced bad update rolls back and the
      rollback is reported on next launch and in status.
- [ ] (Should) Backup ages in status, `opencode-restore --dry-run`,
      `opencode-clean --dry-run` with reclaimable MB.
      *Accept:* dry-runs change nothing (verified by checksums).

### E. Smoothness (must)
- [ ] No white/grey flash, no terminal flash, no connect-page
      flash, no layout jump on reveal; overlay fades (≤200ms) only
      after shell verified; keyboard resize doesn't jump content.
      *Accept:* cold start, warm start, post-update start, and
      server-restart recordings show none of the four flashes.
- [ ] Poll/animation work stops when backgrounded or overlay
      hidden; wake-locks unchanged or tighter.
      *Accept:* no new wake-lock holders; battery stats sane over
      1h idle with server running.

### F. Gates before delivery (must, all)
- [ ] Existing suites green: `tests/run_tests.py`,
      `tests/test_v222_gates.py --sim --strict-assets`,
      `tests/e2e_install_sim.py` — with copy-assertions updated to
      structure assertions where copy changed, counts reported.
- [ ] New tests: denylist pages, shell verification, loading-state
      timing, stage-label resume aliases, diagnose redaction,
      web-state transitions.
- [ ] APK: versionCode 2600 / versionName 2.6.0, same cert,
      debuggable=false, size delta reported and justified (font).
- [ ] Independent review pass (not the integrator) re-checks §A
      and rule zero; device checklist for Arsham: install-over,
      cold start, kill-engine recovery, mid-install resume if
      feasible, font-scale screenshot.
- [ ] Release notes in user language: what changed, what to check,
      how to roll back (previous APK + vault untouched).

### Explicitly out of scope for v2.6.0
Project switcher (§2.8, design only), settings UI, LAN/remote
access, vault encryption decision (still pending from v2.2.2 — flag
to Arsham separately, don't silently bundle), any change to
pairing *mechanism* beyond verification/state (it works; the
failure was detection and presentation).

---

*Bottom line for the integrator:* fix detection, bound every wait,
rename once everywhere, black + white + one font, copy from §3
verbatim, add web control + diagnostics, and prove rule zero with
the gates. Do that and v2.6.0 stops feeling vibe-coded — because
the surface will finally be as considered as the backend already is.*
