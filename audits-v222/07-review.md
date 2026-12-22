# v2.2.2 Independent Review (final gate)

Reviewer: adversarial subagent, read-only except this report.
Scope: run.sh (3166) / inside.sh (1205) vs backups-v221, Java 6 changed files
(+build.gradle), dist/OpenCode-CLI-v2.2.2-arm64.apk (38,001,341 B,
sha256 a53e76d556c4536b2c466a0b0f342e915929c53925d8c69f30068b860ae072b3),
audits 01–06 coverage, gates re-run, 4 spot simulations in /tmp.

## Verdict: DO-NOT-SHIP (until 3 small fixes land, then re-run gates)

The packaging killer is genuinely fixed and the launch path is far stronger
than v2.2.1. But the fixers introduced one credential leak into the
plaintext shared-storage vault, one fail-closed config divergence, and one
wake-lock ordering bug that leaves a reopened session without wake/wifi
locks. All three are small, local fixes; after them this is SHIP-WITH-NOTES.
Shipping as-is would trade "won't open" for "auth token on /sdcard".

Blocking fixes (exact):
1. Vault tar must exclude the new auth/config backups (Finding H1).
2. inside.sh config_bool must accept the same spellings as the host
   (Finding H2).
3. TermuxService must not release the wake lock it just acquired for a
   session that is not yet in the list (Finding H3).

## Gate results (re-run by reviewer)

- `bash -n run.sh` / `bash -n inside.sh`: OK.
- `tests/run_tests.py`: 45 passed, 0 failed.
- `tests/test_v222_gates.py dist/...apk --sim --strict-assets`:
  56 passed, 0 failed, 0 warnings (includes R-vs-arsc 14,377 values,
  cert identical to v2.1.0 baseline, versionCode 2100→2202, assets ==
  source tree, 9 adversarial sims).
- `verify_apk.py dist/...apk`: PASS. R scalar fields match=14309
  mismatch=0; package com.termux, versionCode 2202, versionName 2.2.2;
  signing cert SHA-256
  b6da01480eefd5fbf2cd3771b8d1021ec791304bdd6c4bf41d3faabad48ee5e1
  (same as v2.1.0 → install-over works).
- Secret scan (token-shape grep, counts only) on run.sh, inside.sh,
  build_v222.py, verify_apk.py, test_v222_gates.py, 5 changed Java files,
  build.gradle: 0 token-shaped lines everywhere. build.gradle still
  contains the 2 pre-existing signing-password fields (not printed here);
  unchanged by this release, still a repo-hygiene issue, not a ship gate.

## Installer UI byte-identity: CONFIRMED

UI functions `ui_width()` … end of `run_ui()`:
old backups-v221/run.sh:283–462 vs new run.sh:486–665, both 5,880 bytes,
sha256 1049ea41c9c36699efb750999b955be93894bf48c2171c99262a59d1ae088c97,
diff empty. The wider UI block differs only by 4 added guard lines before
`UI_PCT=0` (VAULT/FILES_ROOT must be absolute and not `/`) — outside the
UI functions, behaviour-preserving for real paths.

## Findings

### HIGH

**H1. New auth backup leaks into the plaintext vault (fixer-introduced).**
inside.sh:549–552 (new) copies `~/.local/share/opencode/auth.json` to
`$STATE/auth.json.bak` on every launch (protect_json_config), and
quarantines corrupt auth as `auth.json.bad-*` beside the original.
run.sh vault_snapshot excludes `home/.local/share/opencode/auth.json`
and `*/auth.json` (748–749, 797) but NOT `auth.json.bak` or
`auth.json.bad-*`; same for `opencode.jsonc.bak` /
`global-opencode.jsonc.bak` (only the two non-jsonc .bak names are
excluded, 770–771). Proven by simulation: tar with the vault exclude
patterns includes `home/.opencode-apk/auth.json.bak`. So the first
weekly/manual snapshot after login puts the OpenCode auth token in
`/sdcard/.opencode-cli/system.tar.gz`, readable by any app with storage
access — exactly what audit 05 C1 and the new vault_status warning claim
is excluded.
Fix: add `--exclude='*/auth.json*'` and
`--exclude='home/.opencode-apk/*.bak'` (and rootfs equivalents) to
vault_snapshot; add `auth.json*` to project_sync/backup/export patterns;
tell Arsham to run opencode-snapshot once after upgrading (replaces any
snapshot that already captured it) — or delete the old snapshot.

**H2. TOR_FAIL_CLOSED / TOR_ENABLED hand-edited spellings diverge host vs inside.**
Host load_config accepts `true/yes/on/"1"/1 # comment` (run.sh:324–329,
parse_config strips quotes/comments). inside.sh config_bool (149–152)
accepts only literal `0|1`, else the default. Proven by simulation
(extracted config_get/config_bool): `TOR_FAIL_CLOSED=true|"1"|yes|on|1 # x`
→ inside reads 0 while host reads 1; `TOR_ENABLED=false|off|"0"` →
inside reads 1 while host reads 0. Result: a user who hand-edits
config.env to `TOR_FAIL_CLOSED=true` gets host-side blocking on
auto/shell, but inside.sh run/shell/export paths (and any direct
inside invocation) launch direct with the real IP — audit 05 C5 not
fully closed. `opencode-config set` normalizes to 0/1, so only
hand-edits hit this, but config.env is a documented user file.
Fix: in config_get strip trailing comment + surrounding quotes; in
config_bool map 1|true|yes|on→1, 0|false|no|off→0 (case-insensitive),
default otherwise. Same for UPDATE_CHECK=false (currently inside
auto-updates anyway).

**H3. Wake lock released immediately after re-acquire for a new session.**
TermuxService.createTermuxSession: ensureServiceStarted() (710) runs
BEFORE `mTermuxSessions.add` (713); same for tasks (594–595).
ensureServiceStarted → actionAcquireWakeLock → updateNotification()
(426). If locks had been idle-released (last session exited >15 s ago,
activity still bound reading the finished screen), updateNotification
sees an empty session list (new one not added yet), idleSince = last
exit, grace passed → actionReleaseWakeLock(false) (1037). The session
is then added with NO wake/wifi lock and nothing re-acquires it until
the next session/task. Background OpenCode/Tor then lose CPU/wifi
protection — the exact signal-9/sleep class this release fights.
If the activity client is null (background task), it can also
requestStopService() with the task about to be added.
Fix: move ensureServiceStarted() after the add in both create paths
(or make actionAcquireWakeLock not call updateNotification, and call
updateNotification explicitly after add — already done at 602/725).

**H4. vault_restore deletes locks it does not own, including the snapshot lock restore_cmd holds.**
run.sh:948–952 removes every `$STATE/.lock-*` except `.lock-launch`.
restore_cmd system acquires `.lock-snapshot` (2500) then calls
vault_restore, which deletes that very lock mid-restore: a concurrent
`opencode-snapshot` can then start and publish a snapshot of the
half-restored tree over the good vault. It also deletes ip-daemon /
ip-rotate / project locks of live processes (daemon pid file is removed
too, 945), so a second IP daemon can start and double-rotate.
Fix: preserve `.lock-launch` and `.lock-snapshot`, and only remove
locks whose owner pid is dead/not-ours (reuse the auto_repair_fast
sweep logic), or drop the loop entirely — lock_acquire already steals
dead-owner locks safely.

**H5. Broken-prefix bootstrap reinstall wipes Debian but keeps the installed marker.**
TermuxInstaller:167: non-empty prefix with non-executable bin/bash →
full bootstrap reinstall, which deletes the whole prefix (212),
including `var/lib/proot-distro` (the Debian rootfs + tools) and
apt-installed proot-distro/tor/git. `$HOME/.opencode-apk/installed`
survives, so run.sh auto mode hits ensure_debian's "was installed, now
broken → run opencode-repair" branch and exits instead of the
first-install/vault-restore path. The app opens to a shell error, not
OpenCode — a new "won't open" variant, triggered by something as small
as a lost exec bit on bash. (Better than trusting a dead prefix
forever, J4, but the recovery is incomplete.)
Fix: when reinstalling for broken bash, also delete/rename
`~/.opencode-apk/installed` (+tools markers) so first_install_ui runs
(vault restore if present, else fresh install), or preserve
`var/lib/proot-distro` across the wipe.

### MEDIUM

**M1. ip-renew on/off is not persisted.** run.sh:2922–2925: `on` sets
IP_RENEW_ENABLED=1 only in-process; `off` stops the daemon but config
still says 1, so the next auto launch ensure_ip_daemon restarts it.
User explicitly turning it off is silently overridden. Fix: persist via
config_cmd set IP_RENEW_ENABLED 0/1 in both branches.

**M2. Direct/shell launches mutate global proxy state under a concurrent auto launch.**
direct mode `rm -f proxy.env` + mark_direct_ok (3075–3079); shell mode
else-branch same (3095–3098). Installed-mode run/shell/direct take no
launch lock, so a second session can delete proxy.env / plant a fresh
direct-ok while an auto launch is between setup_new_ip and inside
apply_proxy → that launch goes direct (and direct-ok makes inside
accept it even with TOR_FAIL_CLOSED=1). Narrow race, real consequence.
Fix: direct-ok should be consumed/unique per launch (e.g. inside
deletes it after honoring, host writes it only immediately before
login — already true — and shell/direct should not rm proxy.env when
tor_running and a launch lock is held by another pid).

**M3. tmux launch-inside lock wait gives up and proceeds unlocked.**
inside.sh:1092–1095 waits ≤10 s then continues without the lock. Two
launches racing a dead pane can then both kill-session: the second
kill can destroy the first's freshly created live session. Fix: if
lock not acquired after wait, attach to existing session if present
instead of doing dead-pane surgery, or wait longer (setup is normally
<1 s; 10 s expiry means something is wedged).

**M4. Read-prompt pane is a softer dead-pane trap.** After OpenCode
exits/Ctrl-C, pane sits at "Press Enter to close" (inside.sh:1105).
Closing and reopening the app reattaches to that prompt, not to
OpenCode; user must press Enter, session closes, reopen again. Better
than the v2.2 corpse, still reads as "app opens but OpenCode doesn't".
Note only; fix would be respawn when pane command is the read prompt
after a clean exit record exists.

**M5. Offline first install can still take very long.** Optional-tools
apt is foreground on first install/new-ip/repair (run.sh:1178–1186,
2×300 s caps), ensure_debian source 5 is `retry timeout 600
proot-distro install` (1378, up to ~30 min), inside ensure_tools
retry×900 s stages. DNS-dead networks usually fail faster than the
caps, and the installer UI shows progress, but audit 02 C5 is
mitigated, not eliminated. Also LXC SHA256SUMS is fetched direct-only
(1330): if direct is filtered but Tor download worked, verification
fails closed and the good download is discarded. Fetch sums via Tor
as fallback.

**M6. ensure_opencode / ensure_tools wait loops can far exceed their nominal budget.**
inside.sh:770–785 polls opencode_bin_ok (timeout 20 s each) every 2 s
for 150 iterations → up to ~55 min if the binary hangs while another
updater holds the lock. Cap by wall-clock deadline instead of count.
Similarly install_once retry×(120 s download + 600 s installer) inside
a run-mode launch with no host timeout.

**M7. Export via Debian includes opencode.json / .opencode/.**
inside.sh export zip excludes (1029–1038) lack `opencode.json` and
`.opencode/*`, which host backup_cmd excludes (1869) and host zip
partially excludes. Host export falls back to Debian exactly when zip
is missing on host — the common path — so a shareable export can carry
project config that may contain provider keys. Fix: add
`'*/opencode.json' '*/opencode.jsonc' '*/.opencode/*' '*/auth.json*'`
to inside export (and host zip).

**M8. Import: size cap is checked after extraction; `.git` file pointer not sanitized.**
run.sh import_cmd extracts, then du-checks stage vs free space
(2558–2563): a zip/tar bomb fills disk before the check. Symlink
zip-slip itself was simulated and is safe with Info-ZIP unzip
(refuses to write through a symlink entry; post-check removes
escaping links — but a bare `..` link target is not matched by the
case patterns at 2551). sanitize_project_git requires `[ -d .git ]`;
an imported `.git` file (gitdir pointer to outside) survives, and
init_project's `git init` then operates on the external gitdir with
its hooks/config. Fix: pre-check uncompressed size from archive
listing; remove `.git` if it is a regular file on import/restore.

**M9. Checkpoint/post-exit kill_tree orphans grandchildren.**
run.sh kill_tree (95–109) TERMs/KILLs direct children only. A tar's
gzip child (or git's children) can survive the 20/30 s time-box and
publish project.tar.gz / write the index after the project lock is
stolen by the next session. Audit 02 H4 / 05 H6 partially remain.
Fix: setsid the checkpoint subshell and kill the process group.

**M10. Java: ensureAsync queue + stale activities.** OpenCodeSetup
single-thread executor (49) queues one ensure per connect/onNewIntent
with no coalescing; each captures an Activity and posts onDone to it.
Guards (isFinishing/isDestroyed/service null) prevent the worst, but a
burst of recreations delays first-session creation behind redundant
full ensure() passes (each fsyncs ~30 wrappers). Coalesce: skip if a
run is already queued/running and just chain onDone. Also
addNewSessionGuarded's catch calls Logger.showToast unguarded — a
throw there propagates on the main thread.

**M11. API 21–25 degradation (not Arsham's SDK 36).** Dex references
java.nio.file.Files.readAllBytes/isSymbolicLink (API 26):
isSymbolicLink is SDK-guarded, readAllBytes is not (pre-existing).
Now step()-caught, so old devices degrade (scripts/hook not refreshed
when same-size) instead of crashing. Display.Mode (API 23) is properly
guarded; FLAG_IMMUTABLE is an inlined constant, harmless pre-23.
No new R references beyond pre-existing resources (gates confirm all
resolve); DebuggingPreferencesFragment in classes7 is the termux_float
variant, unchanged from baseline — the backups-v221/java copy of that
file is the same float variant, so its "diff" vs the termux source
tree is spurious, not a fixer edit.

### LOW / notes

- `STATE/timezone` is read by inside.sh (162) but nothing ever writes
  it: Debian stays UTC. Write it from Java (TimeZone.getDefault().id)
  in ensure(), or drop the code.
- setup_new_ip lock contention returns success if a stale proxy.env
  exists while the holder may be about to delete it (1642–1653);
  start_tor_fresh waiters give up at 40 s and mark tor-fail-at even if
  the holder then succeeds (1535–1542). Both degrade to direct with a
  log, no wedge.
- rotate_ip_inner requires geo lookup success every cycle; if ipapi.co
  is down, every rotation "fails", last-exit-ip is deleted, and after
  3 cycles Tor is rebuilt — churn for a cosmetic check. Accept
  unverified-country rotations as success-with-warning like
  setup_new_ip does.
- config_cmd set uses a predictable tmp name and grep>tmp follows a
  planted symlink (2433–2436); same-uid only. atomic_write elsewhere
  is noclobber-safe. `config set` on a missing config.env creates a
  one-key file (defaults still apply at load).
- HOME/PREFIX relative-path env overrides are not rejected (only
  `/`/empty); STATE/PROJECT could become relative. Same-uid env only.
- Battery/storage "asked" markers are written before the dialog
  shows; a destroyed activity suppresses the ask for 24 h / forever
  (storage). Minor UX.
- Young-clean-exit keep-visible (TermuxService removeTermuxSession)
  also traps an intentional quick `exit` (<60 s) behind a toast +
  Enter. Intentional anti-close trade-off; note for Arsham.
- crash_loop_guard runs install-opencode while still holding the
  launch lock; reopening during it exits after 3 s ("already
  running"). Bounded by login timeouts; acceptable.
- Hook upsert replaces from first MARKER to first MARKER_END even if
  the marker appears inside user text, deleting intervening lines;
  >4 MB .bashrc is left untouched (hook may never install). Acceptable
  trade-offs, logged.

## Coverage: audits 01–06 CRITICAL/HIGH

Fixed = code + gate/sim evidence. Partial = mitigated, gap noted above.
Skipped-by-design per brief: vault encryption/HMAC (05 C1/C2 root),
tar setuid rejection, Ctrl-C orphan in UI block (02 H3), manifest
configChanges, adaptive icon (01 MED-2).

- 01 Packaging: C1 R/arsc mismatch FIXED (surgical transplant, gates
  14,377 R values, 0 moved resources). H1 no APK gate FIXED
  (verify_apk.py + test_v222_gates.py). H2 cert identity FIXED
  (identical cert verified).
- 02 run.sh: C1 corrupt state FIXED. C2 marker+broken Debian PARTIAL
  (repair rebuilds; auto launch errors with instructions; see H5).
  C3 marker-on-success FIXED. C4 optional apt fatal PARTIAL (read-only
  dispatch fixed; foreground optional apt on first install, M5).
  C5 offline Tor hang PARTIAL (40 s bootstrap, 600 s fail backoff,
  60 s deadline; worst case still minutes). C6 retry relaunch FIXED.
  C7 lock scope FIXED (launch/ip-rotate/tor-start/project/snapshot;
  M2/M3 races remain). C8 migration FIXED (app-version gate, cache
  clear, config key backfill, Java hook upsert).
  H1 lock stealing FIXED (pid+starttime, grace waits). H2 pid_is
  substring FIXED (anchored tokens; inside lock still accepts any
  */run.sh). H3 Ctrl-C orphan SKIPPED (UI block, by design).
  H4 checkpoint orphan PARTIAL (prev-killed only + kill_tree; M9).
  H5 post-exit unbounded FIXED (30 s box, lock released first).
  H6 atomic_write FIXED. H7 login opts FIXED (all options probed,
  termux-home copies inside.sh). H8 download chain PARTIAL (bounded,
  checksum fail-closed; M5 sums-via-Tor gap; partial rootfs deleted).
  H9 config parser FIXED host-side (H2 inside divergence remains).
  H10 vault hazards PARTIAL (verify/prev/space/newer-project; H1/H4,
  authenticity skipped). H11 auto_repair_fast PARTIAL (read-only modes
  exempt; still mutates on backup/export/version/new-ip).
- 03 inside: F-01 proxy never applied FIXED (exact-value whitelist
  parser, gates sim). F-02 proxy validation FIXED. F-03 marker trust
  FIXED (core/topup/dev commands verified, markers self-heal).
  F-04 dead tmux pane FIXED (remain-on-exit off, dead-pane kill/
  respawn; M3/M4 notes). F-05 update rollback FIXED (honest rc,
  bin_ok re-check). F-06 JSONC FIXED (string-aware validator).
  F-08 arch/disk/reinstall loops PARTIAL (arch preflight + disk guard;
  M6 wait budgets).
- 04 Java: J1 launcher refresh FIXED (ensure on every connect +
  hook upsert). J2 ensure abort FIXED (per-step Throwable isolation).
  J3 clean-exit close FIXED (young-exit keep + toast; LOW note).
  J4 prefix trust PARTIAL (bash check + reinstall; H5 marker gap).
  J5 native Error escape FIXED (Throwable catches).
  J6 mIsVisible finish FIXED (pending first session). J7 concurrent
  bootstrap FIXED (AtomicBoolean + callback queue). J8 storage
  permission FIXED (delayed, UI thread, once, post-install).
  J9 wake lock/service never stops PARTIAL (idle stop + release;
  H3 reacquire bug). J10 main-thread IO FIXED (ensureAsync; M10).
  J11 onCreate unguarded FIXED. J12 startForeground/PendingIntent
  FIXED (null-notification fallback, FLAG_IMMUTABLE).
- 05 Security: C1 vault plaintext PARTIAL (exclusions greatly expanded
  but H1 auth.bak leak; encryption skipped). C2 authenticity SKIPPED
  by design. C3 tar traversal PARTIAL (member+link+through-symlink
  checks; zip symlink simulated safe; M8 bomb/..-link). C4 .git
  execution PARTIAL (hooks stripped, hardened git flags; M8 gitdir
  file). C5 fail-closed bypass PARTIAL (inside+shell enforce; H2
  spelling divergence, M2 direct-ok race).
  H1 new-IP honesty FIXED (same-IP/avoided/unverified warned,
  fail-closed blocks). H2 secret exclusions PARTIAL (H1, M7).
  H3 download integrity PARTIAL (LXC SHA256SUMS fail-closed;
  OpenCode installer still unpinned, hash logged only).
  H4 proxy.env sourcing FIXED (never sourced, exact whitelist).
  H5 restore/import PARTIAL (import staged + pre-copy; system restore
  still extracts in place; M8). H6 races PARTIAL (locks everywhere;
  H4, M3, M9). H7 permissions PARTIAL (umask 077, mktemp inside,
  0600 state; predictable host tmp names remain).
- 06 Verification: F-01 APK gate FIXED. F-02 dead pane FIXED.
  F-03 dispatch order FIXED. F-04 self-heal probe PARTIAL (probe only
  launch modes + missing marker; auto_repair still broad).
  F-05 version probe FIXED (read-only, 5 s). F-06 time clamp FIXED
  (age_since/stamp_age/newnym clamp; sim-proven). F-07 lock identity
  FIXED. F-08 login retry FIXED. F-09 unverified install success
  PARTIAL (marker set on stage success even if probe fails — by
  design to break the restore loop, logged; ensure_opencode touches
  installed only on verified binary).

No CRITICAL/HIGH item is silently unaddressed: every gap above is
either skipped-by-design or listed as a finding with a fix.

## Spot simulations performed (/tmp, stubs)

1. Vault tar excludes → `auth.json.bak` INCLUDED (H1 proven);
   `auth.json` itself excluded.
2. inside config_bool extraction → true/"1"/yes/on/comment forms read
   as default (H2 proven, table in finding).
3. Zip with symlink entry + file-through-symlink → Info-ZIP unzip
   refuses to write through it, nothing written outside stage
   (zip-slip cleared; import post-check still removes the link).
4. Backup tar excludes → nested `sub/auth.json`,
   `sub/deep/id_rsa`, `sub/credentials.json` all excluded (GNU tar
   basename matching; cleared).

## Bottom line

Fix H1+H2+H3 (est. <30 lines total across inside.sh/run.sh/
TermuxService.java), rebuild classes7 + assets, re-run
test_v222_gates.py --sim --strict-assets + verify_apk.py, then SHIP
with H4/H5/M1–M11 as notes for v2.2.3. Do not ship the current
dist APK as-is: the vault would capture Arsham's OpenCode auth token
in plaintext on shared storage at the first snapshot after login.
