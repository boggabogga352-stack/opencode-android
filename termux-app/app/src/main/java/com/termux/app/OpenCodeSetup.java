package com.termux.app;

import android.app.Activity;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.system.Os;

import com.termux.shared.android.PermissionUtils;
import com.termux.shared.logger.Logger;
import com.termux.shared.termux.TermuxConstants;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.TimeZone;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * OpenCode edition setup.
 *
 * On every launch this refreshes the launcher scripts in $HOME/.opencode-apk
 * from APK assets (so an APK update updates the launcher), installs shell
 * hooks that auto-start OpenCode in the first terminal session, and adds
 * `opencode`, `linux` and `opencode-update` commands to $PREFIX/bin.
 * OpenCode itself is NOT bundled: run.sh downloads Debian (PRoot) and the
 * official OpenCode CLI on first open, then auto-updates it on every open.
 *
 * v2.2.2 hardening: every step is isolated (one failure never aborts the
 * rest), the shell hook block is replaced/upserted instead of
 * append-if-missing (so an APK upgrade can repair a broken old hook), and
 * callers run this on a background thread via {@link #ensureAsync}.
 */
final class OpenCodeSetup {

    private static final String LOG_TAG = "OpenCodeSetup";
    private static final String MARKER = "# >>> opencode-cli-apk >>>";
    private static final String MARKER_END = "# <<< opencode-cli-apk <<<";
    private static final String SHEBANG = "#!/data/data/com.termux/files/usr/bin/bash\n";
    private static final long MAX_HOOK_FILE_BYTES = 4L * 1024 * 1024;
    private static final long MAX_PROPS_FILE_BYTES = 1024L * 1024;
    private static final long BATTERY_ASK_INTERVAL_MS = 24L * 60 * 60 * 1000;

    /** Serializes ensure() so concurrent activity recreations cannot race. */
    private static final Object LOCK = new Object();

    private static final ExecutorService EXECUTOR = Executors.newSingleThreadExecutor(runnable -> {
        Thread thread = new Thread(runnable, "opencode-setup");
        thread.setDaemon(true);
        return thread;
    });

    /**
     * Coalescing state for {@link #ensureAsync}: while one ensure() run is
     * queued/running, later callers only chain their onDone instead of
     * queueing another full pass (each fsyncs ~30 wrappers). Guarded by
     * synchronizing on PENDING_CALLBACKS itself.
     */
    private static boolean sEnsureQueuedOrRunning;
    private static final List<Runnable> PENDING_CALLBACKS = new ArrayList<>();

    /** Wrapper commands installed into $PREFIX/bin: {name, run.sh arguments}. */
    private static final String[][] WRAPPERS = {
        {"opencode", "-- \"$@\""},
        {"linux", "shell \"$@\""},
        {"opencode-update", "update"},
        {"new-ip", "new-ip"},
        {"my-ip", "my-ip"},
        {"opencode-direct", "direct \"$@\""},
        {"opencode-doctor", "doctor"},
        {"oc", "run \"$@\""},
        {"opencode-status", "status"},
        {"opencode-web", "web \"$@\""},
        {"opencode-backup", "backup"},
        {"opencode-logs", "logs"},
        {"opencode-tools", "tools"},
        {"opencode-snapshot", "snapshot"},
        {"opencode-vault", "vault"},
        {"ip-check", "ip-check"},
        {"ip-history", "ip-history"},
        {"opencode-repair", "repair \"$@\""},
        {"ip-renew", "ip-renew \"$@\""},
        {"opencode-export", "export"},
        {"opencode-health", "health"},
        {"opencode-clean", "clean"},
        {"opencode-config", "config \"$@\""},
        {"opencode-help", "help \"$@\""},
        {"opencode-disk", "disk \"$@\""},
        {"opencode-verify", "verify \"$@\""},
        {"opencode-restore", "restore \"$@\""},
        {"opencode-import", "import \"$@\""},
        {"opencode-search-history", "search-history \"$@\""},
    };

    private interface Step {
        void run() throws Exception;
    }

    private static boolean step(String name, Step step) {
        try {
            step.run();
            return true;
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setup step " + name + " failed: " + t);
            return false;
        }
    }

    /**
     * Run ensure() off the main thread (file IO + fsync must not block the
     * first frame), then invoke {@code onDone} on the main thread. onDone
     * always runs, even if setup fails, so session creation is never lost.
     *
     * Coalesced: if a run is already queued/running (activity recreation
     * burst, connect + onNewIntent), this call does not queue another
     * full ensure() pass; its onDone is chained onto the in-flight run
     * and still runs on the main thread after it. The in-flight run uses
     * the first caller's Activity for assets/battery; chained callers
     * re-check their own finishing/service state in onDone as before.
     */
    static void ensureAsync(final Activity activity, final Runnable onDone) {
        synchronized (PENDING_CALLBACKS) {
            if (onDone != null) PENDING_CALLBACKS.add(onDone);
            if (sEnsureQueuedOrRunning) return;
            sEnsureQueuedOrRunning = true;
        }
        try {
            EXECUTOR.execute(() -> {
                try {
                    ensure(activity);
                } catch (Throwable t) {
                    Logger.logError(LOG_TAG, "ensure failed: " + t);
                } finally {
                    postPendingCallbacks();
                }
            });
        } catch (Throwable t) {
            // Executor unavailable: fall back to inline so callers still proceed.
            Logger.logError(LOG_TAG, "ensureAsync fallback: " + t);
            try {
                ensure(activity);
            } catch (Throwable t2) {
                Logger.logError(LOG_TAG, "ensure failed: " + t2);
            }
            // Inline fallback runs on the caller's thread, as before.
            for (Runnable callback : drainPendingCallbacks()) {
                try {
                    callback.run();
                } catch (Throwable t2) {
                    Logger.logError(LOG_TAG, "ensureAsync callback failed: " + t2);
                }
            }
        }
    }

    /** Clear the coalescing flag and take all chained callbacks. */
    private static List<Runnable> drainPendingCallbacks() {
        synchronized (PENDING_CALLBACKS) {
            sEnsureQueuedOrRunning = false;
            List<Runnable> callbacks = new ArrayList<>(PENDING_CALLBACKS);
            PENDING_CALLBACKS.clear();
            return callbacks;
        }
    }

    /** Run every chained onDone on the main thread, each isolated. */
    private static void postPendingCallbacks() {
        final List<Runnable> callbacks = drainPendingCallbacks();
        if (callbacks.isEmpty()) return;
        new Handler(Looper.getMainLooper()).post(() -> {
            for (Runnable callback : callbacks) {
                try {
                    callback.run();
                } catch (Throwable t) {
                    // One caller's failure must not lose the others
                    // (e.g. first-session creation chained behind a
                    // storage-permission callback).
                    Logger.logError(LOG_TAG, "ensureAsync callback failed: " + t);
                }
            }
        });
    }

    static boolean ensure(Activity activity) {
        synchronized (LOCK) {
            return ensureLocked(activity);
        }
    }

    private static boolean ensureLocked(Activity activity) {
        File home = TermuxConstants.TERMUX_HOME_DIR;
        File state = new File(home, ".opencode-apk");
        File prefixBin = new File(TermuxConstants.TERMUX_PREFIX_DIR, "bin");

        boolean ok = true;
        // Critical steps first: launcher scripts, then the shell hook that
        // invokes them. A failure in any later step must not lose these.
        ok &= step("dirs", () -> {
            //noinspection ResultOfMethodCallIgnored
            state.mkdirs();
            //noinspection ResultOfMethodCallIgnored
            new File(home, "opencodefiles").mkdirs();
            //noinspection ResultOfMethodCallIgnored
            new File(home, "workspace").mkdirs(); // legacy, kept for old files
            //noinspection ResultOfMethodCallIgnored
            prefixBin.mkdirs();
        });
        // inside.sh reads $STATE/timezone to set TZ in Debian (proot
        // strips the host env, so the guest otherwise stays UTC).
        // writeFileAtomic no-ops when the zone is unchanged.
        step("timezone", () -> writeFileAtomic(new File(state, "timezone"),
            (TimeZone.getDefault().getID() + "\n").getBytes(StandardCharsets.UTF_8), 0600));
        // Clean first screen: bin/login prints $PREFIX/etc/motd unless
        // ~/.hushlogin exists (bootstrap login script honors it). The
        // first visible thing must be the installer dashboard, not the
        // Termux package motd. Home survives prefix wipes, so this also
        // covers bootstrap reinstalls.
        step("hushlogin", () -> {
            File hush = new File(home, ".hushlogin");
            if (!hush.exists())
                writeFileAtomic(hush, new byte[0], 0600);
        });
        // Bootstrap second stage (postinst scripts) is normally run by
        // etc/profile.d/01-termux-bootstrap-second-stage-fallback.sh in
        // the first login shell, printing "[*] Running postinst..." to
        // the terminal before the dashboard. Run it here instead,
        // silently, before the first session is created; output goes
        // to a log file. The script's atomic lock symlink makes this
        // safe and once-only; on failure the profile.d fallback is
        // kept so the next login retries visibly.
        step("bootstrap-second-stage", () -> runBootstrapSecondStageQuietly(home, state));
        ok &= step("run.sh", () -> copyAsset(activity, "opencode/run.sh", new File(state, "run.sh")));
        ok &= step("inside.sh", () -> copyAsset(activity, "opencode/inside.sh", new File(state, "inside.sh")));

        String hook = "\n" + MARKER + "\n" +
            "# Auto-launch OpenCode in the first interactive Termux session.\n" +
            "# Guarded so shells inside Debian (spawned by OpenCode) don't recurse.\n" +
            "if [ -z \"${OPENCODE_INSIDE:-}\" ] && [ -z \"${OPENCODE_APK_STARTED:-}\" ] " +
            "&& [ ! -f /etc/debian_version ] && [ -t 0 ]; then\n" +
            "  export OPENCODE_APK_STARTED=1\n" +
            "  \"$HOME/.opencode-apk/run.sh\" auto\n" +
            "fi\n" +
            MARKER_END + "\n";
        ok &= step("hook .bashrc", () -> upsertHook(new File(home, ".bashrc"), hook));
        ok &= step("hook .bash_profile", () -> upsertHook(new File(home, ".bash_profile"),
            "\n" + MARKER + "\n[ -f \"$HOME/.bashrc\" ] && . \"$HOME/.bashrc\"\n" + MARKER_END + "\n"));

        for (String[] wrapper : WRAPPERS) {
            String name = wrapper[0];
            String body = SHEBANG + "exec \"$HOME/.opencode-apk/run.sh\" " + wrapper[1] + "\n";
            ok &= step("wrapper " + name, () -> writeExecutable(new File(prefixBin, name), body));
        }
        ok &= step("wrapper opencode-history", () -> writeExecutable(
            new File(prefixBin, "opencode-history"),
            SHEBANG + "exec less +G \"$HOME/session-history.log\"\n"));

        ok &= step("termux.properties", () -> ensureProperties(home));
        step("battery", () -> maybeRequestBattery(activity, state));

        if (!ok)
            Logger.logError(LOG_TAG, "OpenCode setup finished with failures (see steps above)");
        return ok;
    }

    /**
     * Run the Termux bootstrap second stage (package postinst scripts)
     * before the first session, with output redirected to
     * ~/.opencode-apk/bootstrap-second-stage.log instead of the
     * terminal. No-op when the stage already ran (lock symlink
     * present) or the prefix has no second-stage script. On success
     * the profile.d fallback script is removed so it never echoes
     * "Starting fallback run..." in a login shell; on failure it is
     * kept, so the next login retries and the error is visible.
     */
    private static void runBootstrapSecondStageQuietly(File home, File state) throws Exception {
        File prefix = TermuxConstants.TERMUX_PREFIX_DIR;
        File script = new File(prefix,
            "etc/termux/termux-bootstrap/second-stage/termux-bootstrap-second-stage.sh");
        if (!script.isFile()) return;
        File lock = new File(script.getParentFile(), script.getName() + ".lock");
        File fallback = new File(prefix,
            "etc/profile.d/01-termux-bootstrap-second-stage-fallback.sh");
        boolean alreadyRan = lock.exists();
        if (!alreadyRan && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                alreadyRan = java.nio.file.Files.isSymbolicLink(lock.toPath());
            } catch (Exception ignored) {
            }
        }
        if (alreadyRan) {
            // Stage done in a previous life; make sure the fallback
            // never prints anything in a login shell again.
            //noinspection ResultOfMethodCallIgnored
            fallback.delete();
            return;
        }
        try {
            Os.chmod(script.getAbsolutePath(), 0700);
        } catch (Exception ignored) {
        }
        //noinspection ResultOfMethodCallIgnored
        state.mkdirs();
        File logFile = new File(state, "bootstrap-second-stage.log");
        ProcessBuilder builder = new ProcessBuilder(script.getAbsolutePath());
        builder.redirectErrorStream(true);
        builder.redirectOutput(ProcessBuilder.Redirect.appendTo(logFile));
        java.util.Map<String, String> env = builder.environment();
        env.put("HOME", home.getAbsolutePath());
        env.put("PREFIX", prefix.getAbsolutePath());
        env.put("PATH", prefix.getAbsolutePath() + "/bin:/system/bin");
        env.put("TMPDIR", prefix.getAbsolutePath() + "/tmp");
        // Same termux-exec preload bin/login would set for the shell,
        // so postinst scripts with non-Termux shebangs still exec.
        File preload = new File(prefix, "lib/libtermux-exec-ld-preload.so");
        if (!preload.isFile()) preload = new File(prefix, "lib/libtermux-exec.so");
        if (preload.isFile()) env.put("LD_PRELOAD", preload.getAbsolutePath());
        Logger.logInfo(LOG_TAG, "Running bootstrap second stage quietly; log: " + logFile);
        Process process = builder.start();
        // Process.waitFor(timeout, unit) is API 26+; poll instead.
        long deadline = System.currentTimeMillis() + 180_000L;
        int rc;
        while (true) {
            try {
                rc = process.exitValue();
                break;
            } catch (IllegalThreadStateException stillRunning) {
                if (System.currentTimeMillis() >= deadline) {
                    process.destroy();
                    Logger.logError(LOG_TAG,
                        "Bootstrap second stage timed out after 180s; keeping profile.d fallback");
                    return;
                }
                Thread.sleep(100);
            }
        }
        if (rc == 0) {
            //noinspection ResultOfMethodCallIgnored
            fallback.delete();
            Logger.logInfo(LOG_TAG, "Bootstrap second stage finished OK");
        } else {
            Logger.logError(LOG_TAG, "Bootstrap second stage failed (exit " + rc
                + "); see " + logFile + "; keeping profile.d fallback for visible retry");
        }
    }

    private static void ensureProperties(File home) throws Exception {
        // Useful extra keys for the OpenCode TUI; only if user has none.
        File termuxDir = new File(home, ".termux");
        //noinspection ResultOfMethodCallIgnored
        termuxDir.mkdirs();
        File props = new File(termuxDir, "termux.properties");
        if (!props.exists()) {
            writeFileAtomic(props, (
                "extra-keys = [['ESC','/','-','HOME','UP','END','PGUP'],['TAB','CTRL','ALT','LEFT','DOWN','RIGHT','PGDN']]\n" +
                "bell-character = ignore\n" +
                "terminal-cursor-blink-rate = 0\n" +
                "terminal-transcript-rows = 5000\n").getBytes(StandardCharsets.UTF_8), 0600);
        } else {
            if (props.length() > MAX_PROPS_FILE_BYTES) {
                Logger.logError(LOG_TAG, "termux.properties too large (" + props.length()
                    + " bytes); leaving it untouched");
                return;
            }
            // Perf defaults for existing installs: append only if absent.
            String existing = new String(readAllBytesCompat(props),
                StandardCharsets.UTF_8);
            StringBuilder add = new StringBuilder();
            if (!existing.contains("terminal-cursor-blink-rate")) add.append("terminal-cursor-blink-rate = 0\n");
            if (!existing.contains("terminal-transcript-rows")) add.append("terminal-transcript-rows = 5000\n");
            if (add.length() > 0) {
                writeFileAtomic(props, (existing + add).getBytes(StandardCharsets.UTF_8), 0600);
            }
        }
    }

    private static void maybeRequestBattery(Activity activity, File state) {
        // Battery-exemption dialog ONLY after first install finished.
        // Showing dialogs during install backgrounds the app and
        // Android's phantom-process killer SIGKILLs the session.
        // Also ask at most once per 24h instead of on every launch.
        if (!new File(state, "installed").exists()) return;
        if (PermissionUtils.checkIfBatteryOptimizationsDisabled(activity)) return;
        File askedMarker = new File(state, ".battery-asked");
        long now = System.currentTimeMillis();
        if (askedMarker.exists() && now - askedMarker.lastModified() < BATTERY_ASK_INTERVAL_MS)
            return;
        try {
            writeFileAtomic(askedMarker, Long.toString(now).getBytes(StandardCharsets.UTF_8), 0600);
        } catch (Exception ignored) {
            // Marker is best-effort; still ask this once.
        }
        new Handler(Looper.getMainLooper()).postDelayed(() -> {
            try {
                if (!activity.isFinishing() && !activity.isDestroyed() &&
                    !PermissionUtils.checkIfBatteryOptimizationsDisabled(activity)) {
                    PermissionUtils.requestDisableBatteryOptimizations(activity);
                }
            } catch (Throwable ignored) {
                // Some ROMs throw ActivityNotFoundException here;
                // a battery dialog must never crash the app.
            }
        }, 8000);
    }

    /**
     * Insert the marked hook block, or REPLACE the existing marked block
     * with the current one. The old append-if-missing behaviour meant a
     * broken hook from an older version could never be repaired by an
     * APK upgrade. Duplicate marked blocks are collapsed to one.
     */
    private static void upsertHook(File file, String hook) throws Exception {
        String existing = "";
        if (file.exists()) {
            if (file.length() > MAX_HOOK_FILE_BYTES)
                throw new IOException(file.getName() + " too large (" + file.length()
                    + " bytes); leaving it untouched");
            existing = new String(readAllBytesCompat(file),
                StandardCharsets.UTF_8);
        }
        String updated = replaceMarkedBlocks(existing, hook);
        if (!updated.equals(existing))
            writeFileAtomic(file, updated.getBytes(StandardCharsets.UTF_8), 0600);
    }

    private static String replaceMarkedBlocks(String existing, String hook) {
        int start = existing.indexOf(MARKER);
        if (start < 0)
            return existing + hook;
        StringBuilder out = new StringBuilder();
        int cursor = 0;
        boolean inserted = false;
        while (start >= 0) {
            int end = existing.indexOf(MARKER_END, start);
            if (end < 0) break; // unterminated block: keep rest as-is below
            int lineStart = existing.lastIndexOf('\n', start) + 1;
            int lineEnd = existing.indexOf('\n', end);
            int blockEnd = lineEnd >= 0 ? lineEnd + 1 : existing.length();
            out.append(existing, cursor, lineStart);
            if (!inserted) {
                out.append(hook.trim()).append('\n');
                inserted = true;
            }
            cursor = blockEnd;
            start = existing.indexOf(MARKER, cursor);
        }
        out.append(existing.substring(cursor));
        if (!inserted) {
            // Marker present but no end marker (truncated/corrupt hook):
            // append a fresh complete block so auto-launch works again.
            out.append(hook);
        }
        return out.toString();
    }

    private static void copyAsset(Activity activity, String asset, File dest) throws Exception {
        byte[] data;
        try (InputStream in = activity.getAssets().open(asset);
             java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream()) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) != -1) out.write(buf, 0, n);
            data = out.toByteArray();
        }
        writeFileAtomic(dest, data, 0700);
        Os.chmod(dest.getAbsolutePath(), 0700);
    }

    /**
     * Files.readAllBytes is API 26+; on API 21-25 the unguarded call
     * threw NoSuchMethodError inside step() and silently skipped hook /
     * properties refresh. Use it when available, stream-read otherwise.
     */
    private static byte[] readAllBytesCompat(File file) throws IOException {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            return java.nio.file.Files.readAllBytes(file.toPath());
        try (InputStream in = new FileInputStream(file);
             ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) != -1) out.write(buf, 0, n);
            return out.toByteArray();
        }
    }

    private static void writeExecutable(File dest, String content) throws Exception {
        writeFileAtomic(dest, content.getBytes(StandardCharsets.UTF_8), 0700);
        Os.chmod(dest.getAbsolutePath(), 0700);
    }

    private static void writeFileAtomic(File dest, byte[] data, int mode) throws Exception {
        // Preserve a user symlink (e.g. ~/.bashrc -> ~/dotfiles/bashrc)
        // instead of replacing it with a regular file.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                if (java.nio.file.Files.isSymbolicLink(dest.toPath()))
                    dest = dest.getCanonicalFile();
            } catch (Exception ignored) {
            }
        }
        if (dest.isFile() && dest.length() == data.length) {
            byte[] existing = readAllBytesCompat(dest);
            if (java.util.Arrays.equals(existing, data)) return;
        }
        File parent = dest.getAbsoluteFile().getParentFile();
        //noinspection ResultOfMethodCallIgnored
        parent.mkdirs();
        // Unique tmp name: concurrent ensure() calls must not share a tmp file.
        File tmp = new File(parent, dest.getName() + ".tmp." + android.os.Process.myPid()
            + "." + System.nanoTime());
        try (FileOutputStream out = new FileOutputStream(tmp)) {
            out.write(data);
            out.getFD().sync();
        }
        try { Os.chmod(tmp.getAbsolutePath(), mode); } catch (Exception ignored) {}
        if (!tmp.renameTo(dest)) {
            // Rename within the same directory should never fail; if it
            // does, keep the old file intact instead of truncating it.
            try {
                Os.rename(tmp.getAbsolutePath(), dest.getAbsolutePath());
            } catch (Exception e) {
                //noinspection ResultOfMethodCallIgnored
                tmp.delete();
                throw e;
            }
        }
    }
}
