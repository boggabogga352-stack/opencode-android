package com.termux.app;

import android.app.Application;
import android.content.Context;

import com.termux.BuildConfig;
import com.termux.shared.errors.Error;
import com.termux.shared.logger.Logger;
import com.termux.shared.termux.TermuxBootstrap;
import com.termux.shared.termux.TermuxConstants;
import com.termux.shared.termux.crash.TermuxCrashUtils;
import com.termux.shared.termux.file.TermuxFileUtils;
import com.termux.shared.termux.settings.preferences.TermuxAppSharedPreferences;
import com.termux.shared.termux.settings.properties.TermuxAppSharedProperties;
import com.termux.shared.termux.shell.command.environment.TermuxShellEnvironment;
import com.termux.shared.termux.shell.am.TermuxAmSocketServer;
import com.termux.shared.termux.shell.TermuxShellManager;
import com.termux.shared.termux.theme.TermuxThemeUtils;

public class TermuxApplication extends Application {

    private static final String LOG_TAG = "TermuxApplication";

    private interface InitStep {
        void run() throws Exception;
    }

    /** One failing init step must never abort the rest of Application.onCreate. */
    private static void step(String name, InitStep step) {
        try {
            step.run();
        } catch (Throwable t) {
            try {
                Logger.logError(LOG_TAG, "Application init step " + name + " failed: " + t);
            } catch (Throwable ignored) {
            }
        }
    }

    public void onCreate() {
        super.onCreate();

        Context context = getApplicationContext();

        // Set crash handler for the app
        step("crash handler", () -> TermuxCrashUtils.setDefaultCrashHandler(this));

        // Set log config for the app
        step("log config", () -> setLogConfig(context));

        Logger.logDebug("Starting Application");

        // Set TermuxBootstrap.TERMUX_APP_PACKAGE_MANAGER and TermuxBootstrap.TERMUX_APP_PACKAGE_VARIANT
        step("bootstrap variant",
            () -> TermuxBootstrap.setTermuxPackageManagerAndVariant(BuildConfig.TERMUX_PACKAGE_VARIANT));

        // Init app wide SharedProperties loaded from termux.properties.
        // This must succeed or TermuxActivity NPEs on getProperties();
        // TermuxActivity also re-inits defensively if it is null.
        final TermuxAppSharedProperties[] propertiesHolder = new TermuxAppSharedProperties[1];
        step("properties", () -> propertiesHolder[0] = TermuxAppSharedProperties.init(context));
        TermuxAppSharedProperties properties = propertiesHolder[0];

        // Init app wide shell manager
        step("shell manager", () -> TermuxShellManager.init(context));

        // Set NightMode.APP_NIGHT_MODE
        if (properties != null)
            step("night mode", () -> TermuxThemeUtils.setAppNightMode(properties.getNightMode()));

        // Check and create termux files directory. If failed to access it like in case of secondary
        // user or external sd card installation, then don't run files directory related code.
        // NOTE: no early return here - the old code returned before
        // TermuxShellEnvironment.init(), leaving later code half-initialised.
        final boolean[] filesAccessible = {false};
        step("files directory", () -> {
            Error error = TermuxFileUtils.isTermuxFilesDirectoryAccessible(this, true, true);
            filesAccessible[0] = error == null;
            if (filesAccessible[0]) {
                Logger.logInfo(LOG_TAG, "Termux files directory is accessible");

                error = TermuxFileUtils.isAppsTermuxAppDirectoryAccessible(true, true);
                if (error != null) {
                    Logger.logErrorExtended(LOG_TAG, "Create apps/termux-app directory failed\n" + error);
                } else {
                    // Setup termux-am-socket server
                    TermuxAmSocketServer.setupTermuxAmSocketServer(context);
                }
            } else {
                Logger.logErrorExtended(LOG_TAG, "Termux files directory is not accessible\n" + error);
            }
        });

        // Init TermuxShellEnvironment constants and caches after everything has been setup including termux-am-socket server.
        // Always run, even if the files directory checks above failed.
        step("shell environment", () -> TermuxShellEnvironment.init(this));

        if (filesAccessible[0]) {
            step("environment file", () -> TermuxShellEnvironment.writeEnvironmentToFile(this));
        }
    }

    public static void setLogConfig(Context context) {
        try {
            setLogConfigInternal(context);
        } catch (Throwable t) {
            // Logging config must never crash Application.onCreate.
        }
    }

    private static void setLogConfigInternal(Context context) {
        Logger.setDefaultLogTag(TermuxConstants.TERMUX_APP_NAME);

        // Load the log level from shared preferences and set it to the {@link Logger.CURRENT_LOG_LEVEL}
        TermuxAppSharedPreferences preferences = TermuxAppSharedPreferences.build(context);
        if (preferences == null) return;
        preferences.setLogLevel(null, preferences.getLogLevel());
    }

}
