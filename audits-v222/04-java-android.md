# 04 — Java/Android layer deep audit (v2.2.2 fix)

Scope: `OpenCodeSetup`, `TermuxActivity`, `TermuxService`, `TermuxInstaller`,
`TermuxApplication`, session client, `AndroidManifest.xml`, `app/build.gradle`,
`gradle.properties`. Read-only audit; no source changed. UI/flow untouched by
every proposed patch below (backend/lifecycle only) unless stated.
Device context: Galaxy S21 FE, Android SDK 36, `targetSdkVersion=28`,
`minSdkVersion=21`, `compileSdkVersion=36` (`gradle.properties`).

## Baseline facts (proven by diff)

- v2.1.0 → v2.2.1 changed only 3 Java files, all benign improvements:
  `OpenCodeSetup` (more wrappers, battery-dialog try/catch, atomic-write
  fallback no longer truncates), `TermuxActivity` (120 Hz same-resolution
  mode selection), `TermuxService` (wake/wifi lock try/catch, notification
  stop-check before throttle + 15 s grace). **No Java change in v2.2.x
  explains "won't open" by itself** — consistent with the separately
  confirmed packaging/resource-ID root cause. Everything below is latent
  crash/close/stale-state bugs that will still bite after packaging is fixed.
- Current tree == uploaded v2.2.1 source zip (except build dirs/bootstrap zip).
- Assets: `run.sh` 83,927 B / 2,179 lines, `inside.sh` 20,757 B / 539 lines,
  LF-only, correct shebang `#!/data/data/com.termux/files/usr/bin/bash`. OK.

---

## CRITICAL

### J1. Launcher refresh is gated on "no sessions" and the shell hook is never updated — upgrades silently don't apply
- **Where:** `TermuxActivity.java:416-439` (`ensure()` only inside
  `isTermuxSessionsEmpty()` branch), `OpenCodeSetup.java:34,44-45,147`,
  `OpenCodeSetup.java:246-261` (`appendHookIfMissing`).
- **Proven.** `ensure()` copies `run.sh`/`inside.sh` from assets every time it
  runs (content-compare + atomic rename + `chmod 0700` reapplied even when
  identical — that part is correct). But it only runs when the service has
  zero sessions. Because the service holds a wake lock forever and is
  `START_STICKY` (J9), a live session survives activity close; relaunching
  reattaches to the old session and **never refreshes scripts**. Worse, the
  `.bashrc`/`.bash_profile` hook is append-if-marker-missing only: if an old
  hook is broken (recursion, wrong guard, `exit`), **no APK upgrade can ever
  fix it** — marker present ⇒ return. Same for `termux.properties` values
  (append-missing-keys only, `OpenCodeSetup.java:155-175`).
- **Trigger/symptom:** upgrade APK while session/service alive, or any past
  bad hook ⇒ old/broken launcher runs forever; "fixed version still broken".
- **Patch:** (a) call `OpenCodeSetup.ensure()` on every `onServiceConnected`
  (rename-over-running-script is inode-safe for bash) and in `onNewIntent`
  (J13); (b) replace the marked block instead of append-if-missing:
```java
private static void upsertHook(File file, String hook) throws Exception {
    String existing = file.exists()
        ? new String(Files.readAllBytes(file.toPath()), StandardCharsets.UTF_8) : "";
    int s = existing.indexOf(MARKER);
    int e = existing.indexOf("# <<< opencode-cli-apk <<<");
    String updated;
    if (s >= 0 && e > s) {
        int lineStart = existing.lastIndexOf('\n', s) + 1;
        int lineEnd = existing.indexOf('\n', e);
        updated = existing.substring(0, lineStart)
            + hook.trim() + "\n"
            + (lineEnd >= 0 ? existing.substring(lineEnd + 1) : "");
    } else {
        updated = existing + hook;
    }
    if (!updated.equals(existing))
        writeFileAtomic(file, updated.getBytes(StandardCharsets.UTF_8));
}
```
- UI untouched: yes.

### J2. `ensure()` is one giant try/catch that aborts everything and fails silently
- **Where:** `OpenCodeSetup.java:34-196` (single `try`, `catch` at :190 only logs).
- **Proven.** Order is run.sh → inside.sh → 29 wrappers → hook → properties →
  battery. Any single failure (one wrapper path is a directory/symlink,
  `$PREFIX/bin` unwritable, `.bashrc` unreadable/huge/binary, props IO error)
  aborts all remaining steps. Session still starts (`TermuxActivity.java:426-437`
  doesn't check a result — `ensure` returns `void`), so user gets a bare shell
  with no auto-launch and no visible error: looks like "app broken/closes".
  If `copyAsset(run.sh)` itself fails, the *old* run.sh stays and runs.
- **Patch:** per-step isolation, critical steps first, return status:
```java
static boolean ensure(Activity activity) {
    boolean ok = true;
    ok &= step("run.sh",  () -> copyAsset(activity, "opencode/run.sh",  runSh));
    ok &= step("inside.sh", () -> copyAsset(activity, "opencode/inside.sh", insideSh));
    ok &= step("hook",    () -> upsertHook(bashrc, hook));
    for (Wrapper w : WRAPPERS) ok &= step(w.name, () -> writeExecutable(w.file, w.body));
    ok &= step("props",   () -> ensureProperties(props));
    step("battery", () -> maybeRequestBattery(activity));
    return ok;
}
private interface Step { void run() throws Exception; }
private static boolean step(String name, Step s) {
    try { s.run(); return true; }
    catch (Throwable t) { Logger.logError(LOG_TAG, "setup step " + name + " failed: " + t); return false; }
}
```
  Caller: if `!ok`, still start session but the shell hook/run.sh must print
  the failure (shell-layer) — never silent.
- UI untouched: yes.

### J3. Clean shell exit auto-finishes the activity — the "closes fast" amplifier
- **Where:** `terminal/TermuxTerminalSessionActivityClient.java:165-171`
  (exit 0 or 130 ⇒ `removeFinishedSession`), `:426-442` (last session ⇒
  `finishActivityIfNotFinishing()`).
- **Proven (upstream Termux behaviour, wrong for this app).** Any path where
  the login shell exits cleanly seconds after launch — `run.sh auto` ending
  with the shell, an `exit`/`exec` in `.bashrc`, EOF on stdin, hook guard
  misfiring — removes the only session and finishes the activity with **no
  error text ever shown**. Non-zero exits stay open (press-enter screen);
  clean exits vanish. This turns many shell-layer bugs into "app won't open".
- **Patch (backend only):** never auto-finish the last session if it lived
  < 60 s; keep the finished-session screen so the transcript/error is readable:
```java
private long mFirstSessionStartMs; // set in addNewSession when size==0
// in onSessionFinished, replace the else-branch condition:
boolean youngLastSession = service.getTermuxSessionsSize() == 1
    && System.currentTimeMillis() - mFirstSessionStartMs < 60_000;
if ((finishedSession.getExitStatus() == 0 || finishedSession.getExitStatus() == 130
        || isPluginExecutionCommandWithPendingResult) && !youngLastSession) {
    removeFinishedSession(finishedSession);
}
```
  Stronger variant: never auto-remove the *last* session at all in this app;
  user closes via back/notification Exit. Decide in shell-layer fix too
  (run.sh should `exec` a shell or pause on failure, not return to a dying bash).
- UI untouched: yes (existing finished-session view is reused).

### J4. Bootstrap prefix is trusted forever if non-empty — corrupt prefix never repairs
- **Where:** `TermuxInstaller.java:106-113`.
- **Proven.** If `$PREFIX` exists and is not "empty", `whenDone.run()` — no
  check that `bin/login`/`bin/bash` exists or is executable, no bootstrap
  version check. Half-deleted/corrupted prefix (interrupted `apt`, vault
  restore gone wrong, user cleanup) ⇒ session creation falls through
  `login→bash→zsh→fish→sh` to `/system/bin/sh`
  (`termux-shared/.../TermuxSession.java:94-121`): no `.bashrc` hook, no
  run.sh, no OpenCode — or shell dies instantly. APK upgrades never refresh
  the bootstrap either.
- **Patch:** validate before trusting; treat invalid as needs-reinstall
  (existing flow deletes prefix but **not** `$HOME`, so user files survive;
  apt-installed packages are lost — log/toast that):
```java
if (FileUtils.directoryFileExists(TERMUX_PREFIX_DIR_PATH, true)
        && !TermuxFileUtils.isTermuxPrefixDirectoryEmpty()) {
    File bash = new File(TERMUX_PREFIX_DIR, "bin/bash");
    File login = new File(TERMUX_PREFIX_DIR, "bin/login");
    if (bash.canExecute() || login.canExecute()) { whenDone.run(); return; }
    Logger.logError(LOG_TAG, "Prefix exists but no executable shell; reinstalling bootstrap");
    // fall through to install path below
}
```
- UI untouched: yes (existing installer dialog reused).

### J5. Native-load failures are `Error`s and escape every catch — dead black screen
- **Where:** `TermuxInstaller.java:159,226,378-381`
  (`System.loadLibrary("termux-bootstrap")`, thread catches `Exception` only);
  `TermuxActivity.java:428-437` (session creation catches only
  `WindowManager.BadTokenException`); `terminal-emulator/.../JNI.java:9`
  (`loadLibrary("termux")` in static init).
- **Proven mechanism, trigger is packaging-dependent.** `UnsatisfiedLinkError`
  / `NoClassDefFoundError` / OOM are `Throwable`, not `Exception`. In the
  installer thread the `finally` dismisses the progress dialog, `whenDone`
  never runs, no error dialog, no session: activity sits on an empty terminal
  forever. In `addNewSession` it crashes the process outright.
- **Patch:**
```java
// TermuxInstaller thread:
} catch (final Throwable e) {
    showBootstrapErrorDialog(activity, whenDone,
        Logger.getStackTracesMarkdownString(null, Logger.getStackTracesStringArray(e)));
}
// TermuxActivity whenDone:
try { mTermuxTerminalSessionActivityClient.addNewSession(launchFailsafe, null); }
catch (Throwable t) { Logger.logStackTraceWithMessage(LOG_TAG, "addNewSession failed", t); }
```
- UI untouched: yes.

---

## HIGH

### J6. `mIsVisible` race finishes the activity on service connect
- **Where:** `TermuxActivity.java:416-440` (else-branch at :439 `finish()`),
  `mIsVisible` set in `onStart`, cleared in `onStop`.
- **Proven code path; frequency is timing-dependent.** If bind completes
  after `onStop` (user backgrounds instantly, permission/battery dialog,
  slow first frame), activity finishes itself and no session is created;
  wake-locked service stays as zombie (J9). User sees app open-then-close.
- **Patch:** don't finish; defer: set `mPendingFirstSession=true` and create
  it in `onStart()` when visible (guarded by sessions-empty + not already
  created). Same for bootstrap `whenDone` arriving after destroy — currently
  `if (mTermuxService == null) return;` silently drops session creation and
  relies on the recreated activity re-running the whole flow.
- UI untouched: yes.

### J7. Activity recreation during bootstrap starts a second concurrent extraction
- **Where:** `TermuxInstaller.java:117-235` (no in-progress guard);
  `AndroidManifest.xml:47` `configChanges` lacks `uiMode|fontScale|locale|layoutDirection`.
- **Risk (proven mechanism).** Dark-mode schedule flip / font-size / language
  change during first install recreates the activity; new instance calls
  `setupBootstrapIfNeeded` again while the first thread is extracting. Both
  threads delete staging/prefix and extract into the same dirs ⇒ corrupt
  prefix, rename failure, or error dialog. Double `whenDone` can also create
  two sessions both auto-running `run.sh auto`.
- **Patch:** static guard + callback queue in `TermuxInstaller`:
```java
private static final AtomicBoolean BOOTSTRAP_RUNNING = new AtomicBoolean(false);
private static final List<Runnable> PENDING = Collections.synchronizedList(new ArrayList<>());
// in setupBootstrapIfNeeded, before ProgressDialog:
if (!BOOTSTRAP_RUNNING.compareAndSet(false, true)) { PENDING.add(whenDone); return; }
// on success/failure: BOOTSTRAP_RUNNING.set(false); drain PENDING on UI thread
```
  Plus manifest `configChanges` additions above (prevents recreation entirely;
  no visual change).
- UI untouched: yes.

### J8. Storage permission: requested immediately, from a background thread, every cold start if denied
- **Where:** `TermuxActivity.java:422-426` (ensure → request → session, same
  tick), `:794-815` (`new Thread()` → `PermissionUtils.checkAndRequest...`
  which calls `requestPermissions`/toast off the UI thread).
- **Proven.** The dialog lands on top of the first-install flow — exactly the
  backgrounding/phantom-killer hazard the battery-dialog code carefully
  avoids — despite the comment claiming otherwise. If denied, it re-asks on
  every cold start with zero sessions. `targetSdk=28` ⇒ legacy storage path
  (`PermissionUtils.isLegacyExternalStoragePossible`); on Android 16 whether
  `WRITE_EXTERNAL_STORAGE` is still grantable to a target-28 app must be
  **verified on device** — if auto-denied, this is a dialog loop forever.
- **Patch:** request on UI thread, once per install (persisted flag), and
  only after `installed` marker exists (same gate as battery), delayed:
```java
// replace requestStoragePermission(false) in whenDone with:
maybeRequestStorageOnce(); // checks prefs flag + installed marker,
// postDelayed 8s on main looper, isFinishing/isDestroyed guarded, try/catch
```
- UI untouched: yes (same system dialog, sane timing).

### J9. Wake lock always held + `START_STICKY` ⇒ service never stops; grace logic is dead code
- **Where:** `TermuxService.java:124` (acquire in `onCreate`), `:169`
  `START_STICKY`, `:863-887` `updateNotification` (`shouldStop` requires
  `mWakeLock == null`), `:862` `mServiceStartTime` set at construction.
- **Proven.** Nothing releases the wake/wifi lock except the notification
  action, so `shouldStop` is never true: foreground service + partial wake
  lock + wifi lock run forever after the last session exits (battery drain,
  Samsung background-kill attention, stale notification). The v2.2.1 15 s
  grace only applies in the first 15 s of *service* life, not after a session
  exit, and is unreachable while the lock is held anyway.
- **Patch:** track last-session-exit time; release locks and stop after grace
  when no sessions/tasks; keep sticky only while sessions exist:
```java
private volatile long mLastSessionExitMs;
// in onTermuxSessionExited / onAppShellExited: mLastSessionExitMs = now;
// updateNotification:
boolean idle = mShellManager.mTermuxSessions.isEmpty() && mShellManager.mTermuxTasks.isEmpty();
if (idle) {
    long idleFor = System.currentTimeMillis() - mLastSessionExitMs;
    if (mLastSessionExitMs > 0 && idleFor < 15_000) { postDelayed(this::updateNotification, 5_000); notify...; return; }
    actionReleaseWakeLock(false);
    requestStopService();
    return;
}
```
  And return `START_NOT_STICKY` (activity recreates service on next launch);
  if sticky is kept for daemon survival, document why and still release locks.
- UI untouched: yes.

### J10. `ensure()` does all IO + fsync on the main thread
- **Where:** called from `onServiceConnected` (main) `TermuxActivity.java:422`;
  `OpenCodeSetup` reads/compares 31+ files, `out.getFD().sync()` per changed
  file, reads `.bashrc` twice (`:246-261`), `readAllBytes` on props.
- **Proven.** ~104 KB scripts + wrappers compared byte-for-byte every cold
  start on UI thread; a large `.bashrc` or slow flash ⇒ jank/ANR risk during
  the exact "app opening" moment. No size cap on `.bashrc`/props reads (OOM
  if pathological).
- **Patch:** run `ensure()` on a single-thread executor, then post
  `addNewSession` to UI thread (session must wait for hook). Cap hook scan:
  read only last 64 KB / stream-search for marker instead of whole file.
- UI untouched: yes.

### J11. `onCreate` is unguarded until service start — any resource/NPE = won't open
- **Where:** `TermuxActivity.java:195-287`: `reloadProperties()` and
  `setActivityTheme()` before `super.onCreate`, `setContentView`, `setMargins`
  (`findViewById(...).` deref), root view, toolbar, buttons — no try/catch,
  no null checks. `onStop:363` `getDrawer().closeDrawers()` same pattern.
  (120 Hz block :217-235 is correctly guarded and same-resolution — verified good.)
- **Proven mechanism** (this is how the resource-ID shift presented).
  **Patch:** null-guard `getDrawer()`, `setMargins`, toolbar/button lookups;
  wrap non-essential setup (toolbar, extra keys, file-receiver state) in
  try/catch-log so a cosmetic failure can't block session creation. Keep
  content view + service start as the only hard requirements.
- UI untouched: yes.

### J12. `runStartForeground` unguarded; `buildNotification` can return null; PendingIntent flags=0
- **Where:** `TermuxService.java:120,135,208-211,790-855`
  (`PendingIntent.getActivity/getService(...,0)` at :796,839,847;
  `builder == null ⇒ return null` then `startForeground(id, null)`).
- **Proven code, trigger conditional.** Null notification ⇒ crash in
  `onCreate`/`onStartCommand` ⇒ service death loop under `START_STICKY`.
  Flags=0 is legal only because targetSdk=28; it crashes instantly
  (`IllegalArgumentException` mutability) the day targetSdk ≥ 31.
- **Patch:**
```java
private void runStartForeground() {
    try {
        setupNotificationChannel();
        Notification n = buildNotification();
        if (n == null) n = new Notification.Builder(this, TermuxConstants.TERMUX_APP_NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_service_notification)
            .setContentTitle(TermuxConstants.TERMUX_APP_NAME).build();
        startForeground(TermuxConstants.TERMUX_APP_NOTIFICATION_ID, n);
    } catch (Throwable t) { Logger.logError(LOG_TAG, "startForeground failed: " + t); }
}
// all PendingIntents: PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
```
- UI untouched: yes.

---

## MED

### J13. No `onNewIntent` — singleTask relaunch intents are dropped
`TermuxActivity` is `singleTask` (manifest :49) but never overrides
`onNewIntent`. Launcher shortcut "new/failsafe session" (`ACTION_RUN`) and
notification taps while running do nothing; stale intent extras persist.
Patch: override, `setIntent(intent)`, handle `ACTION_RUN` like
`onServiceConnected` does, and re-run `ensure()` (J1). UI untouched: yes.

### J14. Receiver registration fragility
`TermuxActivity.java:950,954` register/unregister with no exported flag and no
try/catch (legal at targetSdk 28; **crashes at targetSdk ≥ 34** for these
custom actions); `onStop` unregister throws if `onStart` registration was
skipped/failed. `SystemEventReceiver.unregisterPackageUpdateEvents` in
`TermuxService.onDestroy:184` likewise unguarded; double-register on service
recreate. Patch: `ContextCompat.registerReceiver(..., RECEIVER_NOT_EXPORTED)`
+ try/catch around every unregister. UI untouched: yes.

### J15. Battery dialog re-asks every launch, mid-TUI
`OpenCodeSetup.java:176-189`: gated on `installed` (good) and try/caught
(good, v2.2.1), but fires 8 s after every cold start until granted, even
while OpenCode TUI is in use; returned `Error` ignored. Patch: persisted
last-asked timestamp, max once/24 h. UI untouched: yes.

### J16. Atomic-write side effects
`OpenCodeSetup.java:220-244`: tmp name is `name.tmp.<pid>` — concurrent
`ensure()` calls (J7 recreation) in same process collide on the same tmp
file; rename replaces symlinked `.bashrc`/`run.sh` with regular files
(breaks user symlinks); everything chmodded `0700` including `.bashrc` and
`termux.properties`. Patch: tmp suffix `+ System.nanoTime()`, resolve symlink
target before write. UI untouched: yes.

### J17. `TermuxApplication.onCreate` unguarded, early-return skips env init
`TermuxApplication.java:21-68`: no try/catch anywhere; if
`isAppsTermuxAppDirectoryAccessible` fails it `return`s before
`TermuxShellEnvironment.init/writeEnvironmentToFile`, leaving later code to
run half-initialised. Patch: wrap each init step, always run env init.
UI untouched: yes.

### J18. Manifest / build.gradle landmines (none fatal today at targetSdk 28 — all fatal on bump or wrong build path)
- No `foregroundServiceType`, no `POST_NOTIFICATIONS`: exempt at target 28,
  mandatory at target 34/33. Do **not** bump targetSdk in v2.2.2.
- `android:extractNativeLibs` absent + `packagingOptions.jniLibs.useLegacyPackaging true`
  (build.gradle): fine if manual packaging honours it; verify in final APK
  (`aapt2 dump xmltree`) — if libs end up stored-uncompressed with
  `extractNativeLibs=false` mismatch, `loadLibrary` fails (J5).
- `usesCleartextTraffic` absent ⇒ false at target 28: Java-layer HTTP blocked
  (shell `curl` unaffected). Only matters if Java ever fetches.
- `android:sharedUserId="com.termux"` (manifest :5): install-over fails if
  real Termux (different cert) is present; also why package must stay `com.termux`.
- `SettingsActivity exported=true` with no permission (manifest :104-107).
- **R8:** `minifyEnabled true` + `shrinkResources true` were switched on in
  v2.2.0's gradle (diff-proven) with proguard rules = only `-dontobfuscate`,
  no JNI/reflection keeps in any module. Shipped dex was manual/unminified,
  so this never actually ran. **Do not let v2.2.2 be the first real R8 build**
  without keeps for `com.termux.terminal.JNI`, `TermuxInstaller.getZip`,
  `LocalSocketManager` natives, `ReportActivity` serialization, Markwon —
  or set `minifyEnabled false, shrinkResources false` to match the proven
  manual build. Also bump `versionCode 2201 → 2202`, `versionName "2.2.2"`,
  and verify `debuggable=false` in the final APK, not just gradle.
- `gradle.properties` contains machine-local proxy/truststore lines — harmless
  on device, breaks other builders; move to `~/.gradle/gradle.properties`.
- UI untouched: yes.

### J19. Back press / drawer / dialogs
`onBackPressed` (:626-634) finishes activity but session+service+wake lock
keep running — relaunch reattaches to old session (compounds J1/J9; user
reads it as "app closed but notification stuck"). `addNewSession` MAX_SESSIONS
dialog and kill-session dialog lack `BadTokenException` guards. Patch: guard
dialogs; decide/document back behaviour (backend only).

---

## Verified good (don't regress)
- Asset copy: content-compare skip, tmp+fsync+rename, chmod 0700 reapplied,
  LF endings, correct shebangs in assets and all 29 wrappers.
- Bootstrap staging-dir + rename; empty-prefix reinstall; progress dialog
  dismissed in `finally`; error dialog with retry.
- Session creation: shell search `login>bash>zsh>fish>sh` with `/system/bin/sh`
  fallback, login-shell argv[0] `-bash`, cwd = validated
  `default-working-directory` else `$HOME`, PATH=`$PREFIX/bin`, transcript
  rows range-clamped. Extra-keys parse failure falls back to defaults.
- 120 Hz: guarded, same-resolution best mode, real refresh rate (v2.2.1).
- Battery request: installed-gated, delayed, destroyed/finishing-checked,
  try/caught (v2.2.1). Wake/wifi lock acquire/release try/caught (v2.2.1).
- Notification update: stop-check before throttle (v2.2.1) — but see J9.
- `onDestroy` unbind guarded; service client references cleared on unbind.

## Suggested v2.2.2 Java patch order
1. J1+J13 (ensure always + hook upsert + onNewIntent) — makes the fix actually reach existing installs.
2. J3 (don't vanish on young clean exit) + J6 (no mIsVisible finish).
3. J2+J5+J11+J12 (fail loud, never dead-screen).
4. J4+J7 (bootstrap validation + concurrency guard + configChanges).
5. J8+J9+J15 (permission timing, service actually stops).
6. J10, J14, J16, J17, J18 (threading, receivers, build hygiene).
