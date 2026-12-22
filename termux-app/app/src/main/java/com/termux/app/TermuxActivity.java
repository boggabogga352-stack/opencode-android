package com.termux.app;

import android.annotation.SuppressLint;
import android.app.AlertDialog;
import android.content.ActivityNotFoundException;
import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.ServiceConnection;
import android.content.SharedPreferences;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.provider.Settings;
import android.view.ContextMenu;
import android.view.ContextMenu.ContextMenuInfo;
import android.view.Gravity;
import android.view.HapticFeedbackConstants;
import android.view.InputDevice;
import android.view.Menu;
import android.view.MenuItem;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.view.inputmethod.InputMethodManager;
import android.webkit.CookieManager;
import android.webkit.DownloadListener;
import android.webkit.HttpAuthHandler;
import android.webkit.SslErrorHandler;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceResponse;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;
import android.widget.ImageButton;
import android.widget.ListView;
import android.widget.RelativeLayout;
import android.widget.Toast;

import com.termux.R;
import com.termux.app.api.file.FileReceiverActivity;
import com.termux.app.terminal.TermuxActivityRootView;
import com.termux.app.terminal.TermuxTerminalSessionActivityClient;
import com.termux.app.terminal.io.TermuxTerminalExtraKeys;
import com.termux.shared.activities.ReportActivity;
import com.termux.shared.activity.ActivityUtils;
import com.termux.shared.activity.media.AppCompatActivityUtils;
import com.termux.shared.data.IntentUtils;
import com.termux.shared.android.PermissionUtils;
import com.termux.shared.data.DataUtils;
import com.termux.shared.termux.TermuxConstants;
import com.termux.shared.termux.TermuxConstants.TERMUX_APP.TERMUX_ACTIVITY;
import com.termux.app.activities.HelpActivity;
import com.termux.app.activities.SettingsActivity;
import com.termux.shared.termux.crash.TermuxCrashUtils;
import com.termux.shared.termux.settings.preferences.TermuxAppSharedPreferences;
import com.termux.app.terminal.TermuxSessionsListViewController;
import com.termux.app.terminal.io.TerminalToolbarViewPager;
import com.termux.app.terminal.TermuxTerminalViewClient;
import com.termux.shared.termux.extrakeys.ExtraKeysView;
import com.termux.shared.termux.interact.TextInputDialogUtils;
import com.termux.shared.logger.Logger;
import com.termux.shared.termux.TermuxUtils;
import com.termux.shared.termux.settings.properties.TermuxAppSharedProperties;
import com.termux.shared.termux.theme.TermuxThemeUtils;
import com.termux.shared.theme.NightMode;
import com.termux.shared.view.ViewUtils;
import com.termux.terminal.TerminalSession;
import com.termux.terminal.TerminalSessionClient;
import com.termux.view.TerminalView;
import com.termux.view.TerminalViewClient;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.appcompat.app.AppCompatActivity;
import androidx.drawerlayout.widget.DrawerLayout;
import androidx.viewpager.widget.ViewPager;

import java.io.File;
import java.io.FileInputStream;
import java.util.HashMap;
import java.util.Map;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * A terminal emulator activity.
 * <p/>
 * See
 * <ul>
 * <li>http://www.mongrel-phones.com.au/default/how_to_make_a_local_service_and_bind_to_it_in_android</li>
 * <li>https://code.google.com/p/android/issues/detail?id=6426</li>
 * </ul>
 * about memory leaks.
 */
public final class TermuxActivity extends AppCompatActivity implements ServiceConnection {

    /**
     * The connection to the {@link TermuxService}. Requested in {@link #onCreate(Bundle)} with a call to
     * {@link #bindService(Intent, ServiceConnection, int)}, and obtained and stored in
     * {@link #onServiceConnected(ComponentName, IBinder)}.
     */
    TermuxService mTermuxService;

    /**
     * The {@link TerminalView} shown in  {@link TermuxActivity} that displays the terminal.
     */
    TerminalView mTerminalView;

    // --- Touch gestures for mouse-tracking TUIs (e.g. OpenCode) ---
    // Implemented in dispatchTouchEvent() below; normal tap/scroll/pinch/
    // selection gestures are always passed through untouched unless a
    // gesture is unambiguously one of: double-tap (toggle keyboard),
    // two-finger tap (right click), or hold-then-drag (mouse drag).
    private long mTouchDownTime;
    private float mTouchDownX, mTouchDownY;
    private boolean mTouchMovedBeforeHold;
    private boolean mTouchDragActive;
    private int mTouchDragLastColumn = -1, mTouchDragLastRow = -1;
    private long mLastTapUpTime;
    private float mLastTapUpX, mLastTapUpY;
    private long mTwoFingerDownTime;
    private float mTwoFingerDownX, mTwoFingerDownY;
    private boolean mTwoFingerMoved;
    private boolean mSuppressNextTouchUp;
    private boolean mEdgeGestureConsumed;
    private float mTwoFingerStartDistance;
    private boolean mTwoFingerSwipeConsumed;

    /** True while a hold-drag mouse gesture is being sent to the TUI. */
    public boolean isTouchDragActive() {
        return mTouchDragActive;
    }

    /** Subtle touch haptic, respecting the system haptic-feedback setting. */
    public void performTouchHaptic(int constant) {
        try {
            if (Settings.System.getInt(getContentResolver(),
                    Settings.System.HAPTIC_FEEDBACK_ENABLED, 1) == 0) return;
        } catch (Exception ignored) { }
        if (mTerminalView != null) mTerminalView.performHapticFeedback(constant);
    }

    /**
     *  The {@link TerminalViewClient} interface implementation to allow for communication between
     *  {@link TerminalView} and {@link TermuxActivity}.
     */
    TermuxTerminalViewClient mTermuxTerminalViewClient;

    /**
     *  The {@link TerminalSessionClient} interface implementation to allow for communication between
     *  {@link TerminalSession} and {@link TermuxActivity}.
     */
    TermuxTerminalSessionActivityClient mTermuxTerminalSessionActivityClient;

    /**
     * Termux app shared preferences manager.
     */
    private TermuxAppSharedPreferences mPreferences;

    /**
     * Termux app SharedProperties loaded from termux.properties
     */
    private TermuxAppSharedProperties mProperties;

    /**
     * The root view of the {@link TermuxActivity}.
     */
    TermuxActivityRootView mTermuxActivityRootView;

    /**
     * The space at the bottom of {@link @mTermuxActivityRootView} of the {@link TermuxActivity}.
     */
    View mTermuxActivityBottomSpaceView;

    /**
     * The terminal extra keys view.
     */
    ExtraKeysView mExtraKeysView;

    /**
     * The client for the {@link #mExtraKeysView}.
     */
    TermuxTerminalExtraKeys mTermuxTerminalExtraKeys;

    /**
     * The termux sessions list controller.
     */
    TermuxSessionsListViewController mTermuxSessionListViewController;

    /**
     * The {@link TermuxActivity} broadcast receiver for various things like terminal style configuration changes.
     */
    private final BroadcastReceiver mTermuxActivityBroadcastReceiver = new TermuxActivityBroadcastReceiver();

    /**
     * The last toast shown, used cancel current toast before showing new in {@link #showToast(String, boolean)}.
     */
    Toast mLastToast;

    /**
     * If between onResume() and onStop(). Note that only one session is in the foreground of the terminal view at the
     * time, so if the session causing a change is not in the foreground it should probably be treated as background.
     */
    private boolean mIsVisible;

    /**
     * If onResume() was called after onCreate().
     */
    private boolean mIsOnResumeAfterOnCreate = false;

    /**
     * If activity was restarted like due to call to {@link #recreate()} after receiving
     * {@link TERMUX_ACTIVITY#ACTION_RELOAD_STYLE}, system dark night mode was changed or activity
     * was killed by android.
     */
    private boolean mIsActivityRecreated = false;

    /**
     * The {@link TermuxActivity} is in an invalid state and must not be run.
     */
    private boolean mIsInvalidState;

    private int mNavBarHeight;

    /** First session deferred because the service connected while not visible. */
    private boolean mPendingFirstSession = false;
    private Intent mPendingFirstSessionIntent;
    /** Guards against creating the first session twice. */
    private boolean mFirstSessionRequested = false;
    private boolean mReceiverRegistered = false;

    private float mTerminalToolbarDefaultHeight;

    // --- OpenCode Web (WebView is the app after install) ---
    // The terminal is only the installer surface. Once setup is
    // installed, a full-screen WebView overlay takes over permanently
    // (no terminal button); the terminal session/server keep running
    // behind it. The page is only loaded once the scripts publish
    // $HOME/.opencode-apk/web-ready (server healthy), so the WebView
    // never shows a connection error page: the native loading screen
    // covers it and retries with backoff until the page finishes.
    // Auto-pair: current OpenCode Web is token based, so basic auth
    // alone lands on its "Connect to a server" page. The scripts
    // publish a fresh pair link in $HOME/.opencode-apk/web-pair-url
    // (then web-ready): http://127.0.0.1:4096/#pair=CODE. We load
    // it once per file mtime behind the loading overlay; the SPA
    // redeems the hash itself and stores the token in localStorage,
    // so later reloads use the plain root. The overlay only lifts
    // once the finished page is verified not to be the connect
    // page. A newer pair file (server restart / new launch) is
    // loaded again automatically to refresh the token.
    private static final int WEB_FILE_CHOOSER_REQUEST = 4711;
    private static final String WEB_PAIR_PREFS = "opencode_web_pair";
    private static final String WEB_PAIR_PREF_HASH = "last_pair_hash";
    private WebView mWebView;
    private FrameLayout mWebOverlay;
    private FrameLayout mWebLoadingOverlay;
    private TextView mWebLoadingText;
    private TextView mWebLoadingSubText;
    private TextView mWebRetryButton;
    private TextView[] mWebStepViews;
    private FrameLayout mWebProgressTrack;
    private View mWebProgressSegment;
    private android.animation.ValueAnimator mWebProgressAnimator;
    private android.animation.ValueAnimator mWebShimmerAnimator;
    private final Handler mWebHandler = new Handler(Looper.getMainLooper());
    private boolean mWebMode;
    private boolean mWebPageReady;
    private boolean mWebLoadInFlight;
    private boolean mWebMainFrameError;
    private String mWebLoadedUrl;
    private String mWebRootUrl;
    private String mWebReadyHash;
    private String mWebServerVersion;
    private int mWebAuthAttempts;
    private long mWebRetryDelayMs = 1000;
    /** SHA-256 of the pair link this process already loaded. */
    private String mWebPairAttemptedHash;
    private boolean mWebPairInFlight;
    /** Bad page seen; waiting for a fresh pair / restart. */
    private boolean mWebAwaitingPair;
    private long mWebAwaitingPairSinceMs;
    private int mWebRepairStage;
    private long mWebLastRepairMs;
    private long mWebCoveredSinceMs;
    private long mWebConfirmedAtMs;
    private long mWebReadyGoneSinceMs;
    private long mWebUnknownSinceMs;
    private int mWebBadProbes;
    private int mWebGoodProbes;
    private int mWebMonitorUnknownProbes;
    private boolean mWebPaused;
    private long mWebLoadStartedMs;
    /** Invalidates stale DOM probes after a new load. */
    private int mWebCheckGeneration;
    private ValueCallback<Uri[]> mWebFileChooserCallback;
    private Bundle mWebSavedState;
    private final Runnable mWebPollRunnable = new Runnable() {
        @Override public void run() {
            if (mWebPaused) return;
            pollOpenCodeWeb();
            if (!mWebPaused)
                mWebHandler.postDelayed(this, mWebPageReady ? 2000 : 500);
        }
    };
    private final Runnable mWebRetryRunnable = new Runnable() {
        @Override public void run() {
            if (!mWebMode || mWebView == null || mWebLoadedUrl == null
                    || mWebPageReady || mWebAwaitingPair || mWebLoadInFlight
                    || mWebPaused)
                return;
            if (webReadyFile().isFile()) {
                // Never reload a consumed one-time pair link.
                loadWebUrl(isPairUrl(mWebLoadedUrl) ? WEB_ROOT_URL : mWebLoadedUrl);
            } else {
                scheduleWebRetry();
            }
        }
    };

    private static final int CONTEXT_MENU_SELECT_URL_ID = 0;
    private static final int CONTEXT_MENU_SHARE_TRANSCRIPT_ID = 1;
    private static final int CONTEXT_MENU_SHARE_SELECTED_TEXT = 10;
    private static final int CONTEXT_MENU_AUTOFILL_USERNAME = 11;
    private static final int CONTEXT_MENU_AUTOFILL_PASSWORD = 2;
    private static final int CONTEXT_MENU_RESET_TERMINAL_ID = 3;
    private static final int CONTEXT_MENU_KILL_PROCESS_ID = 4;
    private static final int CONTEXT_MENU_STYLING_ID = 5;
    private static final int CONTEXT_MENU_TOGGLE_KEEP_SCREEN_ON = 6;
    private static final int CONTEXT_MENU_HELP_ID = 7;
    private static final int CONTEXT_MENU_SETTINGS_ID = 8;
    private static final int CONTEXT_MENU_REPORT_ID = 9;

    private static final String ARG_TERMINAL_TOOLBAR_TEXT_INPUT = "terminal_toolbar_text_input";
    private static final String ARG_ACTIVITY_RECREATED = "activity_recreated";

    private static final String LOG_TAG = "TermuxActivity";

    @Override
    public void onCreate(Bundle savedInstanceState) {
        Logger.logDebug(LOG_TAG, "onCreate");
        mIsOnResumeAfterOnCreate = true;

        if (savedInstanceState != null)
            mIsActivityRecreated = savedInstanceState.getBoolean(ARG_ACTIVITY_RECREATED, false);

        // Delete ReportInfo serialized object files from cache older than 14 days
        try {
            ReportActivity.deleteReportInfoFilesOlderThanXDays(this, 14, false);
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "deleteReportInfoFiles failed: " + t);
        }

        // Load Termux app SharedProperties from disk. Re-init if
        // TermuxApplication failed before init, instead of NPEing here.
        mProperties = TermuxAppSharedProperties.getProperties();
        if (mProperties == null) {
            try {
                mProperties = TermuxAppSharedProperties.init(getApplicationContext());
            } catch (Throwable t) {
                Logger.logError(LOG_TAG, "Properties init failed: " + t);
            }
        }
        try {
            reloadProperties();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "reloadProperties failed: " + t);
        }

        try {
            setActivityTheme();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setActivityTheme failed: " + t);
        }

        super.onCreate(savedInstanceState);

        setContentView(R.layout.activity_termux);
        // High refresh: highest rate at the CURRENT resolution only
        // (some panels offer 120Hz only at reduced resolution, which
        // would blur the terminal), with the panel's real best rate.
        try {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M)
                throw new UnsupportedOperationException("Display.Mode requires API 23");
            android.view.WindowManager.LayoutParams lp = getWindow().getAttributes();
            android.view.Display display = getWindowManager().getDefaultDisplay();
            android.view.Display.Mode current = display.getMode();
            android.view.Display.Mode best = null;
            for (android.view.Display.Mode mode : display.getSupportedModes()) {
                if (mode.getPhysicalWidth() != current.getPhysicalWidth()
                    || mode.getPhysicalHeight() != current.getPhysicalHeight()) continue;
                if (best == null || mode.getRefreshRate() > best.getRefreshRate()) best = mode;
            }
            if (best != null && best.getRefreshRate() > 60f) {
                lp.preferredDisplayModeId = best.getModeId();
                lp.preferredRefreshRate = best.getRefreshRate();
            }
            getWindow().setAttributes(lp);
        } catch (Throwable ignored) {}

        // Load termux shared preferences
        // This will also fail if TermuxConstants.TERMUX_PACKAGE_NAME does not equal applicationId
        mPreferences = TermuxAppSharedPreferences.build(this, true);
        if (mPreferences == null) {
            // An AlertDialog should have shown to kill the app, so we don't continue running activity code
            mIsInvalidState = true;
            return;
        }

        try {
            setMargins();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setMargins failed: " + t);
        }

        mTermuxActivityRootView = findViewById(R.id.activity_termux_root_view);
        if (mTermuxActivityRootView != null) {
            mTermuxActivityRootView.setActivity(this);
            mTermuxActivityRootView.setOnApplyWindowInsetsListener(new TermuxActivityRootView.WindowInsetsListener());
        }
        mTermuxActivityBottomSpaceView = findViewById(R.id.activity_termux_bottom_space_view);

        View content = findViewById(android.R.id.content);
        if (content != null) {
            content.setOnApplyWindowInsetsListener((v, insets) -> {
                mNavBarHeight = insets.getSystemWindowInsetBottom();
                return insets;
            });
        }

        if (mProperties != null && mProperties.isUsingFullScreen()) {
            getWindow().addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN);
        }

        setTermuxTerminalViewAndClients();

        // Non-essential UI setup must never block session creation.
        try {
            setTerminalToolbarView(savedInstanceState);
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setTerminalToolbarView failed: " + t);
        }
        try {
            setSettingsButtonView();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setSettingsButtonView failed: " + t);
        }
        try {
            setNewSessionButtonView();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setNewSessionButtonView failed: " + t);
        }
        try {
            setToggleKeyboardView();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setToggleKeyboardView failed: " + t);
        }
        try {
            if (savedInstanceState != null)
                mWebSavedState = savedInstanceState.getBundle("opencode_web_state");
            setupOpenCodeWebOverlay();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setupOpenCodeWebOverlay failed: " + t);
        }
        try {
            if (mTerminalView != null) registerForContextMenu(mTerminalView);
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "registerForContextMenu failed: " + t);
        }
        try {
            FileReceiverActivity.updateFileReceiverActivityComponentsState(this);
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "updateFileReceiverActivityComponentsState failed: " + t);
        }

        try {
            // Start the {@link TermuxService} and make it run regardless of who is bound to it
            Intent serviceIntent = new Intent(this, TermuxService.class);
            startService(serviceIntent);

            // Attempt to bind to the service, this will call the {@link #onServiceConnected(ComponentName, IBinder)}
            // callback if it succeeds.
            if (!bindService(serviceIntent, this, 0))
                throw new RuntimeException("bindService() failed");
        } catch (Throwable e) {
            Logger.logStackTraceWithMessage(LOG_TAG,"TermuxActivity failed to start TermuxService", e);
            try {
                Logger.showToast(this,
                    getString(e.getMessage() != null && e.getMessage().contains("app is in background") ?
                        R.string.error_termux_service_start_failed_bg : R.string.error_termux_service_start_failed_general),
                    true);
            } catch (Throwable ignored) {
            }
            mIsInvalidState = true;
            return;
        }

        // Send the {@link TermuxConstants#BROADCAST_TERMUX_OPENED} broadcast to notify apps that Termux
        // app has been opened.
        try {
            TermuxUtils.sendTermuxOpenedBroadcast(this);
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "sendTermuxOpenedBroadcast failed: " + t);
        }
    }

    @Override
    public void onStart() {
        super.onStart();

        Logger.logDebug(LOG_TAG, "onStart");

        if (mIsInvalidState) return;

        mIsVisible = true;

        if (mTermuxTerminalSessionActivityClient != null)
            mTermuxTerminalSessionActivityClient.onStart();

        if (mTermuxTerminalViewClient != null)
            mTermuxTerminalViewClient.onStart();

        if (mPreferences != null && mPreferences.isTerminalMarginAdjustmentEnabled())
            addTermuxActivityRootViewGlobalLayoutListener();

        registerTermuxActivityBroadcastReceiver();

        // Service connected while we were not visible: create the first
        // session now instead of having finished the activity (J6).
        if (mPendingFirstSession && mTermuxService != null) {
            mPendingFirstSession = false;
            Intent pendingIntent = mPendingFirstSessionIntent;
            mPendingFirstSessionIntent = null;
            startFirstSession(pendingIntent);
        }
    }

    @Override
    public void onResume() {
        super.onResume();

        Logger.logVerbose(LOG_TAG, "onResume");

        if (mIsInvalidState) return;

        if (mTermuxTerminalSessionActivityClient != null)
            mTermuxTerminalSessionActivityClient.onResume();

        if (mTermuxTerminalViewClient != null)
            mTermuxTerminalViewClient.onResume();

        // Check if a crash happened on last run of the app or if a plugin crashed and show a
        // notification with the crash details if it did
        TermuxCrashUtils.notifyAppCrashFromCrashLogFile(this, LOG_TAG);

        mIsOnResumeAfterOnCreate = false;

        mWebPaused = false;
        if (mWebView != null) mWebView.onResume();
        mWebHandler.removeCallbacks(mWebPollRunnable);
        mWebHandler.post(mWebPollRunnable);
        // Re-verify a revealed page after resume; it may have
        // degraded to a no-server page while backgrounded.
        if (mWebMode && mWebPageReady) {
            mWebHandler.removeCallbacks(mWebMonitorRunnable);
            mWebHandler.post(mWebMonitorRunnable);
        }
        else if (mWebMode) startWebLoadingAnimations();
    }

    @Override
    protected void onPause() {
        super.onPause();
        mWebPaused = true;
        mWebHandler.removeCallbacks(mWebPollRunnable);
        mWebHandler.removeCallbacks(mWebRetryRunnable);
        mWebHandler.removeCallbacks(mWebMonitorRunnable);
        stopWebLoadingAnimations();
        if (mWebView != null) mWebView.onPause();
        // Persist the pairing session cookie across process death.
        try { CookieManager.getInstance().flush(); } catch (Throwable ignored) {}
    }

    @Override
    protected void onStop() {
        super.onStop();

        Logger.logDebug(LOG_TAG, "onStop");

        if (mIsInvalidState) return;

        mIsVisible = false;

        if (mTermuxTerminalSessionActivityClient != null)
            mTermuxTerminalSessionActivityClient.onStop();

        if (mTermuxTerminalViewClient != null)
            mTermuxTerminalViewClient.onStop();

        removeTermuxActivityRootViewGlobalLayoutListener();

        unregisterTermuxActivityBroadcastReceiver();
        DrawerLayout drawer = getDrawer();
        if (drawer != null) drawer.closeDrawers();
    }

    @Override
    public void onDestroy() {
        mWebHandler.removeCallbacks(mWebPollRunnable);
        mWebHandler.removeCallbacks(mWebRetryRunnable);
        mWebHandler.removeCallbacks(mWebMonitorRunnable);
        stopWebLoadingAnimations();
        mWebCheckGeneration++;
        if (mWebView != null) {
            try {
                if (mWebFileChooserCallback != null) {
                    mWebFileChooserCallback.onReceiveValue(null);
                    mWebFileChooserCallback = null;
                }
                mWebView.stopLoading();
                mWebView.setWebViewClient(null);
                mWebView.setWebChromeClient(null);
                ViewGroup parent = (ViewGroup) mWebView.getParent();
                if (parent != null) parent.removeView(mWebView);
                mWebView.destroy();
            } catch (Throwable ignored) {
            }
            mWebView = null;
        }
        super.onDestroy();

        Logger.logDebug(LOG_TAG, "onDestroy");

        if (mIsInvalidState) return;

        if (mTermuxService != null) {
            // Do not leave service and session clients with references to activity.
            try {
                mTermuxService.unsetTermuxTerminalSessionClient();
            } catch (Throwable ignored) {
            }
            mTermuxService = null;
        }

        try {
            unbindService(this);
        } catch (Throwable e) {
            // ignore.
        }
    }

    @Override
    public void onSaveInstanceState(@NonNull Bundle savedInstanceState) {
        Logger.logVerbose(LOG_TAG, "onSaveInstanceState");

        super.onSaveInstanceState(savedInstanceState);
        if (mWebView != null) {
            Bundle webState = new Bundle();
            mWebView.saveState(webState);
            savedInstanceState.putBundle("opencode_web_state", webState);
        }
        saveTerminalToolbarTextInput(savedInstanceState);
        savedInstanceState.putBoolean(ARG_ACTIVITY_RECREATED, true);
    }





    /**
     * Part of the {@link ServiceConnection} interface. The service is bound with
     * {@link #bindService(Intent, ServiceConnection, int)} in {@link #onCreate(Bundle)} which will cause a call to this
     * callback method.
     */
    @Override
    public void onServiceConnected(ComponentName componentName, IBinder service) {
        Logger.logDebug(LOG_TAG, "onServiceConnected");

        mTermuxService = ((TermuxService.LocalBinder) service).service;

        try {
            setTermuxSessionsListView();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setTermuxSessionsListView failed: " + t);
        }

        final Intent intent = getIntent();
        setIntent(null);

        if (mTermuxService.isTermuxSessionsEmpty()) {
            if (mIsVisible) {
                startFirstSession(intent);
            } else {
                // Service connected while not in foreground. Do NOT finish:
                // that turned a slow bind / instant backgrounding into
                // "app opens then closes" with a zombie service. Defer
                // first-session creation to onStart().
                Logger.logDebug(LOG_TAG, "Service connected while not visible; deferring first session");
                mPendingFirstSession = true;
                mPendingFirstSessionIntent = intent;
            }
        } else {
            // Refresh launcher scripts/hook on EVERY connect, not only when
            // there are zero sessions: a live session survives activity
            // close, so gating ensure() on zero sessions meant APK upgrades
            // never reached existing installs. Rename-over-running-script
            // is inode-safe for bash.
            OpenCodeSetup.ensureAsync(TermuxActivity.this, this::maybeRequestStorageOnce);
            // If termux was started from launcher "New session" shortcut and activity is recreated,
            // then the original intent will be re-delivered, resulting in a new session being re-added
            // each time.
            if (!mIsActivityRecreated && intent != null && Intent.ACTION_RUN.equals(intent.getAction())) {
                // Android 7.1 app shortcut from res/xml/shortcuts.xml.
                boolean isFailSafe = intent.getBooleanExtra(TERMUX_ACTIVITY.EXTRA_FAILSAFE_SESSION, false);
                addNewSessionGuarded(isFailSafe);
            } else {
                try {
                    mTermuxTerminalSessionActivityClient.setCurrentSession(mTermuxTerminalSessionActivityClient.getCurrentStoredSessionOrLast());
                } catch (Throwable t) {
                    Logger.logError(LOG_TAG, "setCurrentSession failed: " + t);
                }
            }
        }

        // Update the {@link TerminalSession} and {@link TerminalEmulator} clients.
        try {
            mTermuxService.setTermuxTerminalSessionClient(mTermuxTerminalSessionActivityClient);
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setTermuxTerminalSessionClient failed: " + t);
        }
    }

    /** Bootstrap (if needed) -> refresh launcher -> create first session. */
    private void startFirstSession(final Intent intent) {
        if (mFirstSessionRequested) return;
        mFirstSessionRequested = true;

        boolean launchFailsafe = false;
        if (intent != null && intent.getExtras() != null) {
            launchFailsafe = intent.getExtras().getBoolean(TERMUX_ACTIVITY.EXTRA_FAILSAFE_SESSION, false);
        }
        final boolean failsafe = launchFailsafe;

        TermuxInstaller.setupBootstrapIfNeeded(TermuxActivity.this, () -> {
            if (mTermuxService == null) {
                // Activity destroyed during bootstrap; the recreated
                // activity re-runs this flow with its own guard flag.
                mFirstSessionRequested = false;
                return;
            }
            // OpenCode CLI edition: install launcher + auto-start hooks
            // (off the main thread), then start the session so the shell
            // hook is in place before bash reads it.
            OpenCodeSetup.ensureAsync(TermuxActivity.this, () -> {
                maybeRequestStorageOnce();
                if (mTermuxService == null || isFinishing() || isDestroyed()) {
                    mFirstSessionRequested = false;
                    return;
                }
                addNewSessionGuarded(failsafe);
            });
        });
    }

    private void addNewSessionGuarded(boolean launchFailsafe) {
        try {
            mTermuxTerminalSessionActivityClient.addNewSession(launchFailsafe, null);
        } catch (Throwable t) {
            // Throwable, not just BadTokenException: native-load Errors
            // (UnsatisfiedLinkError/NoClassDefFoundError) used to crash
            // the process here with no trace.
            try {
                Logger.logStackTraceWithMessage(LOG_TAG, "addNewSession failed", t);
            } catch (Throwable ignored) {
            }
            try {
                Logger.showToast(this, "Failed to start session: " + t, true);
            } catch (Throwable ignored) {
                // A toast failure must not crash the main thread or skip
                // the pending-first-session bookkeeping below.
            }
            mFirstSessionRequested = false;
            if (mTermuxService == null || mTermuxService.isTermuxSessionsEmpty())
                mPendingFirstSession = true;
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        // singleTask activity: relaunch intents (launcher shortcut,
        // notification tap) arrive here and used to be dropped entirely.
        setIntent(intent);
        if (mIsInvalidState || mTermuxService == null) return;
        setIntent(null);

        if (mTermuxService.isTermuxSessionsEmpty()) {
            mFirstSessionRequested = false;
            if (mIsVisible) {
                startFirstSession(intent);
            } else {
                mPendingFirstSession = true;
                mPendingFirstSessionIntent = intent;
            }
        } else {
            OpenCodeSetup.ensureAsync(TermuxActivity.this, this::maybeRequestStorageOnce);
            if (intent != null && Intent.ACTION_RUN.equals(intent.getAction())) {
                boolean isFailSafe = intent.getBooleanExtra(TERMUX_ACTIVITY.EXTRA_FAILSAFE_SESSION, false);
                addNewSessionGuarded(isFailSafe);
            }
        }
    }

    /**
     * Storage permission, sane timing: only after first install finished
     * (the shell installer asks for itself during install), delayed, on
     * the UI thread, and at most once ever from the Java side. The old
     * code asked immediately, from a background thread, on every cold
     * start if denied.
     */
    private void maybeRequestStorageOnce() {
        new Handler(Looper.getMainLooper()).postDelayed(() -> {
            try {
                if (isFinishing() || isDestroyed()) return;
                File state = new File(TermuxConstants.TERMUX_HOME_DIR, ".opencode-apk");
                if (!new File(state, "installed").exists()) return;
                if (PermissionUtils.checkStoragePermission(this,
                        PermissionUtils.isLegacyExternalStoragePossible(this))) {
                    TermuxInstaller.setupStorageSymlinks(this);
                    return;
                }
                File askedMarker = new File(state, ".storage-asked");
                if (askedMarker.exists()) return;
                try {
                    //noinspection ResultOfMethodCallIgnored
                    state.mkdirs();
                    //noinspection ResultOfMethodCallIgnored
                    askedMarker.createNewFile();
                } catch (Throwable ignored) {
                }
                requestStoragePermission(false);
            } catch (Throwable t) {
                Logger.logError(LOG_TAG, "maybeRequestStorageOnce failed: " + t);
            }
        }, 8000);
    }

    @Override
    public void onServiceDisconnected(ComponentName name) {
        Logger.logDebug(LOG_TAG, "onServiceDisconnected");

        // Respect being stopped from the {@link TermuxService} notification action.
        finishActivityIfNotFinishing();
    }






    private void reloadProperties() {
        if (mProperties == null) return;
        mProperties.loadTermuxPropertiesFromDisk();

        if (mTermuxTerminalViewClient != null)
            mTermuxTerminalViewClient.onReloadProperties();
    }



    private void setActivityTheme() {
        if (mProperties == null) return;
        // Update NightMode.APP_NIGHT_MODE
        TermuxThemeUtils.setAppNightMode(mProperties.getNightMode());

        // Set activity night mode. If NightMode.SYSTEM is set, then android will automatically
        // trigger recreation of activity when uiMode/dark mode configuration is changed so that
        // day or night theme takes affect.
        AppCompatActivityUtils.setNightMode(this, NightMode.getAppNightMode().getName(), true);
    }

    private void setMargins() {
        if (mProperties == null) return;
        RelativeLayout relativeLayout = findViewById(R.id.activity_termux_root_relative_layout);
        if (relativeLayout == null) return;
        int marginHorizontal = mProperties.getTerminalMarginHorizontal();
        int marginVertical = mProperties.getTerminalMarginVertical();
        ViewUtils.setLayoutMarginsInDp(relativeLayout, marginHorizontal, marginVertical, marginHorizontal, marginVertical);
    }



    public void addTermuxActivityRootViewGlobalLayoutListener() {
        if (getTermuxActivityRootView() != null)
            getTermuxActivityRootView().getViewTreeObserver().addOnGlobalLayoutListener(getTermuxActivityRootView());
    }

    public void removeTermuxActivityRootViewGlobalLayoutListener() {
        if (getTermuxActivityRootView() != null)
            getTermuxActivityRootView().getViewTreeObserver().removeOnGlobalLayoutListener(getTermuxActivityRootView());
    }



    /**
     * Touch gestures layered over the terminal without breaking existing
     * behaviour. Everything is passed to super (tap click, scroll, pinch
     * zoom, text selection) except:
     *  - double-tap: also toggles the soft keyboard (both clicks still
     *    reach the TUI, so double-click semantics are preserved);
     *  - two-finger tap (quick, still): right-click mouse event;
     *  - hold still &gt;250ms, then drag (mouse tracking only): mouse
     *    press/move/release drag. A swipe that starts moving immediately
     *    is always a scroll, never a drag, so scrolling cannot break.
     */
    @Override
    public boolean dispatchTouchEvent(MotionEvent event) {
        // Web mode: touches belong to the WebView, never to the
        // terminal gesture layer (overlay covers the terminal bounds).
        if (mWebMode) return super.dispatchTouchEvent(event);
        if (mTerminalView == null || event.isFromSource(InputDevice.SOURCE_MOUSE)
                || !isTouchOnTerminalView(event)) {
            return super.dispatchTouchEvent(event);
        }

        final int slop = ViewConfiguration.get(this).getScaledTouchSlop() * 2;
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                mTouchDownTime = event.getEventTime();
                mTouchDownX = event.getRawX();
                mTouchDownY = event.getRawY();
                mTouchMovedBeforeHold = false;
                mTwoFingerMoved = false;
                mEdgeGestureConsumed = false;
                mTwoFingerSwipeConsumed = false;
                break;

            case MotionEvent.ACTION_POINTER_DOWN:
                if (event.getPointerCount() == 2) {
                    mTwoFingerDownTime = event.getEventTime();
                    mTwoFingerDownX = (event.getRawX(0) + event.getRawX(1)) / 2f;
                    mTwoFingerDownY = (event.getRawY(0) + event.getRawY(1)) / 2f;
                    mTwoFingerMoved = false;
                    mTwoFingerStartDistance = (float) Math.hypot(
                        event.getRawX(0) - event.getRawX(1),
                        event.getRawY(0) - event.getRawY(1));
                }
                break;

            case MotionEvent.ACTION_MOVE:
                if (event.getPointerCount() >= 2) {
                    float midX = (event.getRawX(0) + event.getRawX(1)) / 2f;
                    float midY = (event.getRawY(0) + event.getRawY(1)) / 2f;
                    if (Math.hypot(midX - mTwoFingerDownX, midY - mTwoFingerDownY) > slop)
                        mTwoFingerMoved = true;
                    // Two-finger swipe: down = paste, up = copy menu.
                    // Pinch-safe: finger distance must stay near-constant.
                    float density = getResources().getDisplayMetrics().density;
                    float dist = (float) Math.hypot(event.getRawX(0) - event.getRawX(1),
                        event.getRawY(0) - event.getRawY(1));
                    float dy2 = midY - mTwoFingerDownY;
                    float dx2 = midX - mTwoFingerDownX;
                    if (!mTwoFingerSwipeConsumed && Math.abs(dy2) > 90 * density
                            && Math.abs(dy2) > Math.abs(dx2) * 2
                            && mTwoFingerStartDistance > 0
                            && Math.abs(dist - mTwoFingerStartDistance) < mTwoFingerStartDistance * 0.18f
                            && event.getEventTime() - mTwoFingerDownTime < 600) {
                        mTwoFingerSwipeConsumed = true;
                        mSuppressNextTouchUp = true;
                        performTouchHaptic(HapticFeedbackConstants.VIRTUAL_KEY);
                        if (dy2 > 0) {
                            if (mTermuxTerminalViewClient != null)
                                mTermuxTerminalViewClient.doPaste();
                        } else if (mTerminalView.isSelectingText()) {
                            mTerminalView.showContextMenu();
                        } else if (mTermuxTerminalViewClient != null) {
                            mTermuxTerminalViewClient.onToggleSoftKeyboardRequest();
                        }
                        return true;
                    }
                    if (mTwoFingerSwipeConsumed) return true;
                    break;
                }
                // Edge gestures: left edge swipe-in = sessions drawer,
                // right edge swipe-in = extra-keys toolbar toggle.
                // Horizontal-dominant, quick, from the outer 28dp only,
                // so normal scroll/pinch/selection cannot trigger them.
                if (mEdgeGestureConsumed) return true;
                {
                    float density = getResources().getDisplayMetrics().density;
                    int[] loc = new int[2];
                    mTerminalView.getLocationOnScreen(loc);
                    float startRelX = mTouchDownX - loc[0];
                    float dxE = event.getRawX() - mTouchDownX;
                    float dyE = event.getRawY() - mTouchDownY;
                    boolean quick = event.getEventTime() - mTouchDownTime < 500;
                    if (quick && Math.abs(dxE) > 80 * density
                            && Math.abs(dxE) > Math.abs(dyE) * 2
                            && !mTerminalView.isSelectingText()) {
                        if (startRelX < 28 * density && dxE > 0) {
                            mEdgeGestureConsumed = true;
                            mSuppressNextTouchUp = true;
                            performTouchHaptic(HapticFeedbackConstants.VIRTUAL_KEY);
                            DrawerLayout drawer = getDrawer();
                            if (drawer != null) drawer.openDrawer(Gravity.LEFT);
                            return true;
                        }
                        if (startRelX > mTerminalView.getWidth() - 28 * density && dxE < 0) {
                            mEdgeGestureConsumed = true;
                            mSuppressNextTouchUp = true;
                            performTouchHaptic(HapticFeedbackConstants.VIRTUAL_KEY);
                            toggleTerminalToolbar();
                            return true;
                        }
                    }
                }
                float dx = event.getRawX() - mTouchDownX;
                float dy = event.getRawY() - mTouchDownY;
                boolean beyondSlop = Math.hypot(dx, dy) > slop;
                long heldMs = event.getEventTime() - mTouchDownTime;
                if (beyondSlop && heldMs < 250) mTouchMovedBeforeHold = true;

                if (mTouchDragActive) {
                    sendTouchMouseEvent(event, 32 /* left button moved */, true, false);
                    return true;
                }
                if (beyondSlop && heldMs >= 250 && !mTouchMovedBeforeHold
                        && isMouseTrackingActive() && !mTerminalView.isSelectingText()) {
                    // Hold-then-drag: press at the original touch point,
                    // then report movement. Consume from here so the view
                    // does not also scroll or start text selection.
                    mTouchDragActive = true;
                    mTouchDragLastColumn = -1;
                    mTouchDragLastRow = -1;
                    sendTouchMouseEventAt(mTouchDownX, mTouchDownY, 0 /* left */, true);
                    sendTouchMouseEvent(event, 32, true, false);
                    performTouchHaptic(HapticFeedbackConstants.VIRTUAL_KEY);
                    return true;
                }
                break;

            case MotionEvent.ACTION_POINTER_UP:
                if (event.getPointerCount() == 2 && !mTwoFingerMoved
                        && event.getEventTime() - mTwoFingerDownTime < 300
                        && isMouseTrackingActive()) {
                    // Two-finger tap = right click. Consume this and the
                    // final ACTION_UP so no left click/keyboard follows.
                    sendTouchMouseEventAt(mTwoFingerDownX, mTwoFingerDownY, 2 /* right */, true);
                    sendTouchMouseEventAt(mTwoFingerDownX, mTwoFingerDownY, 2, false);
                    performTouchHaptic(HapticFeedbackConstants.VIRTUAL_KEY);
                    mSuppressNextTouchUp = true;
                    mLastTapUpTime = 0;
                    return true;
                }
                break;

            case MotionEvent.ACTION_UP:
                if (mTouchDragActive) {
                    sendTouchMouseEvent(event, 0, false, true);
                    mTouchDragActive = false;
                    mLastTapUpTime = 0;
                    return true;
                }
                if (mSuppressNextTouchUp) {
                    mSuppressNextTouchUp = false;
                    return true;
                }
                boolean isTap = event.getEventTime() - mTouchDownTime < 300
                    && Math.hypot(event.getRawX() - mTouchDownX,
                                  event.getRawY() - mTouchDownY) <= slop;
                if (isTap) {
                    boolean isDoubleTap = mLastTapUpTime > 0
                        && event.getEventTime() - mLastTapUpTime < 350
                        && Math.hypot(event.getRawX() - mLastTapUpX,
                                      event.getRawY() - mLastTapUpY) <= slop * 3;
                    if (isDoubleTap) {
                        mLastTapUpTime = 0;
                        performTouchHaptic(HapticFeedbackConstants.VIRTUAL_KEY);
                        if (mTermuxTerminalViewClient != null)
                            mTermuxTerminalViewClient.onToggleSoftKeyboardRequest();
                    } else {
                        mLastTapUpTime = event.getEventTime();
                        mLastTapUpX = event.getRawX();
                        mLastTapUpY = event.getRawY();
                        // Immediate keyboard on tap-up (no 300ms wait for
                        // single-tap-confirmed); client dedupes the later
                        // callback. Skip while selecting text.
                        if (!mTerminalView.isSelectingText()
                                && mTermuxTerminalViewClient != null) {
                            performTouchHaptic(HapticFeedbackConstants.KEYBOARD_TAP);
                            mTermuxTerminalViewClient.showSoftKeyboardOnTap();
                        }
                    }
                } else {
                    mLastTapUpTime = 0;
                }
                break;

            case MotionEvent.ACTION_CANCEL:
                if (mTouchDragActive) {
                    sendTouchMouseEvent(event, 0, false, true);
                    mTouchDragActive = false;
                    return true;
                }
                mSuppressNextTouchUp = false;
                break;
        }
        return super.dispatchTouchEvent(event);
    }

    private boolean isTouchOnTerminalView(MotionEvent event) {
        int[] location = new int[2];
        mTerminalView.getLocationOnScreen(location);
        float x = event.getRawX(), y = event.getRawY();
        return x >= location[0] && x < location[0] + mTerminalView.getWidth()
            && y >= location[1] && y < location[1] + mTerminalView.getHeight();
    }

    private boolean isMouseTrackingActive() {
        return mTerminalView.mEmulator != null && mTerminalView.mEmulator.isMouseTrackingActive();
    }

    /** Send a mouse event for a raw-screen point (converted to a cell). */
    private void sendTouchMouseEventAt(float rawX, float rawY, int button, boolean pressed) {
        if (!isMouseTrackingActive()) return;
        int[] location = new int[2];
        mTerminalView.getLocationOnScreen(location);
        MotionEvent copy = MotionEvent.obtain(0, 0, MotionEvent.ACTION_DOWN,
            rawX - location[0], rawY - location[1], 0);
        int[] columnAndRow = mTerminalView.getColumnAndRow(copy, false);
        copy.recycle();
        mTerminalView.mEmulator.sendMouseEvent(button, columnAndRow[0] + 1, columnAndRow[1] + 1, pressed);
    }

    /**
     * Send a mouse event for the current touch point. For drag moves,
     * duplicate cells are skipped; {@code force} always sends (release).
     */
    private void sendTouchMouseEvent(MotionEvent event, int button, boolean pressed, boolean force) {
        if (!isMouseTrackingActive()) return;
        int[] location = new int[2];
        mTerminalView.getLocationInWindow(location);
        MotionEvent copy = MotionEvent.obtain(event);
        copy.offsetLocation(-location[0], -location[1]);
        int[] columnAndRow = mTerminalView.getColumnAndRow(copy, false);
        copy.recycle();
        if (!force && columnAndRow[0] == mTouchDragLastColumn && columnAndRow[1] == mTouchDragLastRow)
            return;
        mTouchDragLastColumn = columnAndRow[0];
        mTouchDragLastRow = columnAndRow[1];
        mTerminalView.mEmulator.sendMouseEvent(button, columnAndRow[0] + 1, columnAndRow[1] + 1, pressed);
    }

    /** Modern dark extra-keys bar with comfortable touch targets. */
    private void styleExtraKeysView() {
        if (mExtraKeysView == null) return;
        float density = getResources().getDisplayMetrics().density;
        mExtraKeysView.setBackgroundColor(0xFF101014);
        int pad = Math.round(4 * density);
        mExtraKeysView.setPadding(pad, pad, pad, pad);
        for (int i = 0; i < mExtraKeysView.getChildCount(); i++) {
            View child = mExtraKeysView.getChildAt(i);
            child.setMinimumHeight(Math.round(44 * density));
            child.setPadding(pad, pad, pad, pad);
        }
    }

    private void setTermuxTerminalViewAndClients() {
        // Set termux terminal view and session clients
        mTermuxTerminalSessionActivityClient = new TermuxTerminalSessionActivityClient(this);
        mTermuxTerminalViewClient = new TermuxTerminalViewClient(this, mTermuxTerminalSessionActivityClient);

        // Set termux terminal view
        mTerminalView = findViewById(R.id.terminal_view);
        if (mTerminalView != null)
            mTerminalView.setTerminalViewClient(mTermuxTerminalViewClient);

        if (mTermuxTerminalViewClient != null)
            mTermuxTerminalViewClient.onCreate();

        if (mTermuxTerminalSessionActivityClient != null)
            mTermuxTerminalSessionActivityClient.onCreate();
    }

    private void setTermuxSessionsListView() {
        ListView termuxSessionsListView = findViewById(R.id.terminal_sessions_list);
        if (termuxSessionsListView == null || mTermuxService == null) return;
        mTermuxSessionListViewController = new TermuxSessionsListViewController(this, mTermuxService.getTermuxSessions());
        termuxSessionsListView.setAdapter(mTermuxSessionListViewController);
        termuxSessionsListView.setOnItemClickListener(mTermuxSessionListViewController);
        termuxSessionsListView.setOnItemLongClickListener(mTermuxSessionListViewController);
    }



    private void setTerminalToolbarView(Bundle savedInstanceState) {
        mTermuxTerminalExtraKeys = new TermuxTerminalExtraKeys(this, mTerminalView,
            mTermuxTerminalViewClient, mTermuxTerminalSessionActivityClient);

        final ViewPager terminalToolbarViewPager = getTerminalToolbarViewPager();
        if (terminalToolbarViewPager == null) return;
        if (mPreferences != null && mPreferences.shouldShowTerminalToolbar()) terminalToolbarViewPager.setVisibility(View.VISIBLE);

        ViewGroup.LayoutParams layoutParams = terminalToolbarViewPager.getLayoutParams();
        mTerminalToolbarDefaultHeight = layoutParams.height;

        setTerminalToolbarHeight();

        String savedTextInput = null;
        if (savedInstanceState != null)
            savedTextInput = savedInstanceState.getString(ARG_TERMINAL_TOOLBAR_TEXT_INPUT);

        terminalToolbarViewPager.setAdapter(new TerminalToolbarViewPager.PageAdapter(this, savedTextInput));
        terminalToolbarViewPager.addOnPageChangeListener(new TerminalToolbarViewPager.OnPageChangeListener(this, terminalToolbarViewPager));
    }

    private void setTerminalToolbarHeight() {
        final ViewPager terminalToolbarViewPager = getTerminalToolbarViewPager();
        if (terminalToolbarViewPager == null) return;

        ViewGroup.LayoutParams layoutParams = terminalToolbarViewPager.getLayoutParams();
        if (layoutParams == null || mProperties == null) return;
        layoutParams.height = Math.round(mTerminalToolbarDefaultHeight *
            (mTermuxTerminalExtraKeys == null || mTermuxTerminalExtraKeys.getExtraKeysInfo() == null ? 0 : mTermuxTerminalExtraKeys.getExtraKeysInfo().getMatrix().length) *
            mProperties.getTerminalToolbarHeightScaleFactor());
        terminalToolbarViewPager.setLayoutParams(layoutParams);
    }

    public void toggleTerminalToolbar() {
        final ViewPager terminalToolbarViewPager = getTerminalToolbarViewPager();
        if (terminalToolbarViewPager == null) return;

        final boolean showNow = mPreferences.toogleShowTerminalToolbar();
        Logger.showToast(this, (showNow ? getString(R.string.msg_enabling_terminal_toolbar) : getString(R.string.msg_disabling_terminal_toolbar)), true);
        terminalToolbarViewPager.setVisibility(showNow ? View.VISIBLE : View.GONE);
        if (showNow && isTerminalToolbarTextInputViewSelected()) {
            // Focus the text input view if just revealed.
            findViewById(R.id.terminal_toolbar_text_input).requestFocus();
        }
    }

    private void saveTerminalToolbarTextInput(Bundle savedInstanceState) {
        if (savedInstanceState == null) return;

        final EditText textInputView = findViewById(R.id.terminal_toolbar_text_input);
        if (textInputView != null) {
            String textInput = textInputView.getText().toString();
            if (!textInput.isEmpty()) savedInstanceState.putString(ARG_TERMINAL_TOOLBAR_TEXT_INPUT, textInput);
        }
    }



    private void setSettingsButtonView() {
        ImageButton settingsButton = findViewById(R.id.settings_button);
        if (settingsButton == null) return;
        settingsButton.setOnClickListener(v -> {
            ActivityUtils.startActivity(this, new Intent(this, SettingsActivity.class));
        });
    }

    private void setNewSessionButtonView() {
        View newSessionButton = findViewById(R.id.new_session_button);
        if (newSessionButton == null) return;
        newSessionButton.setOnClickListener(v -> mTermuxTerminalSessionActivityClient.addNewSession(false, null));
        newSessionButton.setOnLongClickListener(v -> {
            TextInputDialogUtils.textInput(TermuxActivity.this, R.string.title_create_named_session, null,
                R.string.action_create_named_session_confirm, text -> mTermuxTerminalSessionActivityClient.addNewSession(false, text),
                R.string.action_new_session_failsafe, text -> mTermuxTerminalSessionActivityClient.addNewSession(true, text),
                -1, null, null);
            return true;
        });
    }

    private void setToggleKeyboardView() {
        View toggleKeyboardButton = findViewById(R.id.toggle_keyboard_button);
        if (toggleKeyboardButton == null) return;
        toggleKeyboardButton.setOnClickListener(v -> {
            if (mTermuxTerminalViewClient != null)
                mTermuxTerminalViewClient.onToggleSoftKeyboardRequest();
            DrawerLayout drawer = getDrawer();
            if (drawer != null) drawer.closeDrawers();
        });

        toggleKeyboardButton.setOnLongClickListener(v -> {
            toggleTerminalToolbar();
            return true;
        });
    }





    @SuppressLint("RtlHardcoded")
    @Override
    public void onBackPressed() {
        if (mWebMode && mWebView != null) {
            if (mWebPageReady && mWebView.canGoBack()) {
                mWebView.goBack();
                return;
            }
            // Web is the app: never reveal the terminal; minimize.
            moveTaskToBack(true);
            return;
        }
        DrawerLayout drawer = getDrawer();
        if (drawer != null && drawer.isDrawerOpen(Gravity.LEFT)) {
            drawer.closeDrawers();
        } else {
            finishActivityIfNotFinishing();
        }
    }

    public void finishActivityIfNotFinishing() {
        // prevent duplicate calls to finish() if called from multiple places
        if (!TermuxActivity.this.isFinishing()) {
            finish();
        }
    }

    /** Show a toast and dismiss the last one if still visible. */
    public void showToast(String text, boolean longDuration) {
        if (text == null || text.isEmpty()) return;
        if (mLastToast != null) mLastToast.cancel();
        mLastToast = Toast.makeText(TermuxActivity.this, text, longDuration ? Toast.LENGTH_LONG : Toast.LENGTH_SHORT);
        mLastToast.setGravity(Gravity.TOP, 0, 0);
        mLastToast.show();
    }



    // ================= OpenCode Web overlay =================
    // v2.6.0 state machine. The overlay is the app until the real
    // OpenCode shell is positively verified in the DOM; connect /
    // no-server / error pages are never revealed. They trigger the
    // repair ladder instead: fresh pair (web-repair-request=pair),
    // then server restart (=restart), then a native error card
    // with Retry. After reveal, a monitor probe keeps watching:
    // if the SPA degrades to a no-server page mid-session, the
    // overlay re-covers and repair runs again. Pair codes are
    // one-time and expire in 5 minutes, so identity is the SHA-256
    // of the pair file, never its mtime, and a fresh pair is only
    // loaded when the page actually needs one (never over a
    // confirmed working page).

    private static final String WEB_ORIGIN = "http://127.0.0.1:4096";
    private static final String WEB_ROOT_URL = WEB_ORIGIN + "/";

    private File webStateDir() {
        return new File(TermuxConstants.TERMUX_HOME_DIR, ".opencode-apk");
    }

    private String readWebStateFile(String name) {
        File f = new File(webStateDir(), name);
        if (!f.isFile() || f.length() > 8192) return null;
        try (FileInputStream in = new FileInputStream(f)) {
            byte[] buf = new byte[(int) f.length()];
            int off = 0, n;
            while (off < buf.length && (n = in.read(buf, off, buf.length - off)) > 0) off += n;
            String text = new String(buf, 0, off, "UTF-8").trim();
            return text.isEmpty() ? null : text;
        } catch (Throwable t) {
            return null;
        }
    }

    /** Origin is pinned exactly: the password/token must never be
     *  sent to any other host or port (port-squatter defence). */
    private boolean isLocalWebUrl(String url) {
        if (url == null) return false;
        try {
            Uri uri = Uri.parse(url);
            return "http".equals(uri.getScheme())
                && "127.0.0.1".equals(uri.getHost())
                && uri.getPort() == 4096;
        } catch (Throwable t) {
            return false;
        }
    }

    private File webReadyFile() {
        return new File(webStateDir(), "web-ready");
    }

    private String readWebUrl() {
        String ready = readWebStateFile("web-ready");
        if (ready != null) {
            String first = ready.split("\\n")[0].trim();
            if (isLocalWebUrl(first)) return first;
        }
        String url = readWebStateFile("web-url");
        return isLocalWebUrl(url) ? url : null;
    }

    private String readWebReadyField(String key) {
        String ready = readWebStateFile("web-ready");
        if (ready == null) return null;
        for (String line : ready.split("\\n")) {
            if (line.startsWith(key + "="))
                return line.substring(key.length() + 1).trim();
        }
        return null;
    }

    private static String sha256Hex(String text) {
        try {
            java.security.MessageDigest md =
                java.security.MessageDigest.getInstance("SHA-256");
            byte[] digest = md.digest(text.getBytes("UTF-8"));
            StringBuilder sb = new StringBuilder();
            for (byte b : digest) sb.append(String.format("%02x", b));
            return sb.toString();
        } catch (Throwable t) {
            return text;
        }
    }

    private boolean isPairUrl(String url) {
        if (!isLocalWebUrl(url)) return false;
        try {
            Uri uri = Uri.parse(url);
            String fragment = uri.getFragment();
            if (fragment != null && fragment.startsWith("pair=")
                    && fragment.length() > 5)
                return true;
            String query = uri.getQuery();
            return query != null && (query.startsWith("password=")
                || query.contains("&password="));
        } catch (Throwable t) {
            return false;
        }
    }

    private boolean isConnectEndpointUrl(String url) {
        if (!isLocalWebUrl(url)) return false;
        try {
            String path = Uri.parse(url).getPath();
            return path != null && (path.equals("/auth/connect")
                || path.startsWith("/auth/connect/"));
        } catch (Throwable t) {
            return false;
        }
    }

    private String readWebPairUrl() {
        String text = readWebStateFile("web-pair-url");
        if (text == null) return null;
        String first = text.split("\\n")[0].trim();
        return isPairUrl(first) ? first : null;
    }

    private String webPairHash() {
        String url = readWebPairUrl();
        return url == null ? null : sha256Hex(url);
    }

    private String pairedPairHash() {
        try {
            return getSharedPreferences(WEB_PAIR_PREFS, Context.MODE_PRIVATE)
                .getString(WEB_PAIR_PREF_HASH, null);
        } catch (Throwable t) {
            return null;
        }
    }

    private void markPaired(String pairHash) {
        if (pairHash == null) return;
        try {
            getSharedPreferences(WEB_PAIR_PREFS, Context.MODE_PRIVATE)
                .edit().putString(WEB_PAIR_PREF_HASH, pairHash).apply();
        } catch (Throwable ignored) {
        }
    }

    private boolean pairUnconfirmed() {
        return mWebPairAttemptedHash != null
            && !mWebPairAttemptedHash.equals(pairedPairHash());
    }

    /** Ask the backend watchdog for help. Enum-only file, written
     *  atomically; the script consumes it before acting. */
    private void requestWebRepair(String action) {
        long now = System.currentTimeMillis();
        if (now - mWebLastRepairMs < 8000) return;
        mWebLastRepairMs = now;
        try {
            File dir = webStateDir();
            //noinspection ResultOfMethodCallIgnored
            dir.mkdirs();
            File tmp = new File(dir, "web-repair-request.tmp");
            try (java.io.FileOutputStream out = new java.io.FileOutputStream(tmp)) {
                out.write((action + "\n").getBytes("UTF-8"));
                out.getFD().sync();
            }
            File dest = new File(dir, "web-repair-request");
            if (!tmp.renameTo(dest)) {
                //noinspection ResultOfMethodCallIgnored
                tmp.delete();
            }
        } catch (Throwable ignored) {
        }
    }

    // ---- fonts (bundled Geist + Newsreader, OFL; system fallback) ----
    private android.graphics.Typeface webFont(String asset) {
        try {
            return android.graphics.Typeface.createFromAsset(getAssets(), asset);
        } catch (Throwable t) {
            return android.graphics.Typeface.DEFAULT;
        }
    }

    private boolean webReducedMotion() {
        try {
            return Settings.Global.getFloat(getContentResolver(),
                Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f;
        } catch (Throwable t) {
            return false;
        }
    }

    private int webDp(float dp) {
        return Math.round(dp * getResources().getDisplayMetrics().density);
    }

    private TextView webText(String text, float sp, int color,
                             android.graphics.Typeface font) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setTextSize(sp);
        tv.setTextColor(color);
        tv.setTypeface(font);
        tv.setGravity(Gravity.CENTER);
        tv.setLayoutParams(new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT));
        return tv;
    }

    /** Pure-black Vercel-style loading screen. Full-width column
     *  with padding (the old WRAP_CONTENT box clipped text on both
     *  sides), serif wordmark, shimmering status text, hairline
     *  progress with a travelling segment, truthful step row. */
    private FrameLayout buildWebLoadingOverlay() {
        android.graphics.Typeface serif = webFont("fonts/Newsreader-Medium.ttf");
        android.graphics.Typeface sans = webFont("fonts/Geist-Regular.ttf");
        android.graphics.Typeface sansMed = webFont("fonts/Geist-Medium.ttf");

        FrameLayout overlay = new FrameLayout(this);
        overlay.setBackgroundColor(0xFF000000);
        overlay.setClickable(true);
        overlay.setFocusable(true);

        LinearLayout col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        col.setGravity(Gravity.CENTER_HORIZONTAL);
        col.setPadding(webDp(32), webDp(24), webDp(32), webDp(24));
        FrameLayout.LayoutParams colParams = new FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT);
        colParams.gravity = Gravity.CENTER;
        overlay.addView(col, colParams);

        TextView eyebrow = webText("YOUR CODING AGENT, ON YOUR PHONE",
            10.5f, 0xFF737373, sansMed);
        eyebrow.setLetterSpacing(0.18f);
        col.addView(eyebrow);

        TextView wordmark = webText("OpenCode", 40, 0xFFFAFAFA, serif);
        wordmark.setPadding(0, webDp(10), 0, 0);
        col.addView(wordmark);

        // Hairline progress: 160x2dp track, travelling white segment.
        FrameLayout track = new FrameLayout(this);
        track.setBackgroundColor(0xFF262626);
        LinearLayout.LayoutParams trackParams = new LinearLayout.LayoutParams(
            webDp(160), Math.max(2, webDp(2)));
        trackParams.gravity = Gravity.CENTER_HORIZONTAL;
        trackParams.topMargin = webDp(34);
        mWebProgressSegment = new View(this);
        mWebProgressSegment.setBackgroundColor(0xFFFAFAFA);
        track.addView(mWebProgressSegment, new FrameLayout.LayoutParams(
            webDp(48), ViewGroup.LayoutParams.MATCH_PARENT));
        col.addView(track, trackParams);
        mWebProgressTrack = track;

        mWebLoadingText = webText("Starting server", 17, 0xFFFAFAFA, sansMed);
        mWebLoadingText.setPadding(0, webDp(26), 0, 0);
        mWebLoadingText.setSingleLine(true);
        col.addView(mWebLoadingText);

        mWebLoadingSubText = webText("Starting the on-device OpenCode server",
            13.5f, 0xFFA1A1A1, sans);
        mWebLoadingSubText.setPadding(0, webDp(8), 0, 0);
        mWebLoadingSubText.setMinHeight(webDp(42));
        mWebLoadingSubText.setMaxLines(2);
        col.addView(mWebLoadingSubText);

        // Step row: 01 Start · 02 Pair · 03 Open
        LinearLayout steps = new LinearLayout(this);
        steps.setOrientation(LinearLayout.HORIZONTAL);
        steps.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams stepsParams = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT);
        stepsParams.topMargin = webDp(18);
        mWebStepViews = new TextView[3];
        String[] labels = {"01  Start", "02  Pair", "03  Open"};
        for (int i = 0; i < 3; i++) {
            TextView step = webText(labels[i], 11.5f, 0xFF525252, sansMed);
            step.setLayoutParams(new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT));
            step.setPadding(webDp(10), 0, webDp(10), 0);
            mWebStepViews[i] = step;
            steps.addView(step);
        }
        col.addView(steps, stepsParams);

        // Retry appears only after a long cover / repair exhaustion.
        mWebRetryButton = new TextView(this);
        mWebRetryButton.setText("Retry");
        mWebRetryButton.setTextSize(14);
        mWebRetryButton.setTypeface(sansMed);
        mWebRetryButton.setTextColor(0xFF000000);
        mWebRetryButton.setGravity(Gravity.CENTER);
        android.graphics.drawable.GradientDrawable retryBg =
            new android.graphics.drawable.GradientDrawable();
        retryBg.setColor(0xFFFAFAFA);
        retryBg.setCornerRadius(webDp(999));
        mWebRetryButton.setBackground(retryBg);
        LinearLayout.LayoutParams retryParams = new LinearLayout.LayoutParams(
            webDp(132), webDp(44));
        retryParams.gravity = Gravity.CENTER_HORIZONTAL;
        retryParams.topMargin = webDp(26);
        mWebRetryButton.setLayoutParams(retryParams);
        mWebRetryButton.setVisibility(View.GONE);
        mWebRetryButton.setOnClickListener(v -> onWebRetryTapped());
        col.addView(mWebRetryButton);

        TextView footer = webText("127.0.0.1:4096 · on-device", 11,
            0xFF525252, sans);
        FrameLayout.LayoutParams footerParams = new FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT);
        footerParams.gravity = Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL;
        footerParams.bottomMargin = webDp(28);
        overlay.addView(footer, footerParams);
        return overlay;
    }

    private void startWebLoadingAnimations() {
        if (webReducedMotion() || mWebLoadingOverlay == null
                || mWebLoadingOverlay.getVisibility() != View.VISIBLE)
            return;
        // Travelling progress segment.
        if (mWebProgressAnimator == null && mWebProgressSegment != null) {
            mWebProgressAnimator = android.animation.ValueAnimator.ofFloat(0f, 1f);
            mWebProgressAnimator.setDuration(1400);
            mWebProgressAnimator.setRepeatCount(
                android.animation.ValueAnimator.INFINITE);
            mWebProgressAnimator.setInterpolator(
                new android.view.animation.AccelerateDecelerateInterpolator());
            mWebProgressAnimator.addUpdateListener(a -> {
                if (mWebProgressSegment == null || mWebProgressTrack == null) return;
                float f = (Float) a.getAnimatedValue();
                float travel = mWebProgressTrack.getWidth()
                    - mWebProgressSegment.getWidth();
                if (travel > 0) mWebProgressSegment.setTranslationX(f * travel);
            });
        }
        if (mWebProgressAnimator != null && !mWebProgressAnimator.isRunning())
            mWebProgressAnimator.start();
        // Shimmer sweep across the status text (moving text).
        if (mWebShimmerAnimator == null && mWebLoadingText != null) {
            mWebShimmerAnimator = android.animation.ValueAnimator.ofFloat(-1f, 2f);
            mWebShimmerAnimator.setDuration(1800);
            mWebShimmerAnimator.setRepeatCount(
                android.animation.ValueAnimator.INFINITE);
            mWebShimmerAnimator.addUpdateListener(a -> {
                if (mWebLoadingText == null) return;
                float w = mWebLoadingText.getWidth();
                if (w <= 0) return;
                float f = (Float) a.getAnimatedValue();
                android.graphics.LinearGradient gradient =
                    new android.graphics.LinearGradient(
                        f * w, 0, (f + 0.55f) * w, 0,
                        new int[]{0xFF737373, 0xFFFAFAFA, 0xFF737373},
                        new float[]{0f, 0.5f, 1f},
                        android.graphics.Shader.TileMode.CLAMP);
                mWebLoadingText.getPaint().setShader(gradient);
                mWebLoadingText.invalidate();
            });
        }
        if (mWebShimmerAnimator != null && !mWebShimmerAnimator.isRunning())
            mWebShimmerAnimator.start();
    }

    private void stopWebLoadingAnimations() {
        if (mWebProgressAnimator != null) mWebProgressAnimator.cancel();
        if (mWebShimmerAnimator != null) mWebShimmerAnimator.cancel();
        if (mWebLoadingText != null) {
            mWebLoadingText.getPaint().setShader(null);
            mWebLoadingText.invalidate();
        }
    }

    private void setWebStep(int step) {
        if (mWebStepViews == null) return;
        for (int i = 0; i < mWebStepViews.length; i++) {
            if (mWebStepViews[i] == null) continue;
            mWebStepViews[i].setTextColor(
                i < step ? 0xFFA1A1A1 : i == step ? 0xFFFAFAFA : 0xFF525252);
        }
    }

    /** Create a fully configured WebView (also used after renderer death). */
    @SuppressLint("SetJavaScriptEnabled")
    private WebView createOpenCodeWebView() {
        WebView webView = new WebView(this);
        webView.setBackgroundColor(0xFF000000);
        webView.setFocusable(true);
        webView.setFocusableInTouchMode(true);
        webView.setScrollBarStyle(View.SCROLLBARS_INSIDE_OVERLAY);
        webView.setVerticalScrollBarEnabled(false);
        webView.setHorizontalScrollBarEnabled(false);
        webView.setOverScrollMode(View.OVER_SCROLL_NEVER);
        WebSettings settings = webView.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setJavaScriptCanOpenWindowsAutomatically(false);
        settings.setSupportMultipleWindows(false);
        settings.setDomStorageEnabled(true);
        settings.setDatabaseEnabled(true);
        settings.setCacheMode(WebSettings.LOAD_DEFAULT);
        settings.setMediaPlaybackRequiresUserGesture(false);
        settings.setLoadsImagesAutomatically(true);
        settings.setBlockNetworkImage(false);
        // Mobile SPA: respect its viewport, never desktop-zoom it.
        settings.setSupportZoom(false);
        settings.setBuiltInZoomControls(false);
        settings.setDisplayZoomControls(false);
        settings.setUseWideViewPort(true);
        settings.setLoadWithOverviewMode(false);
        settings.setTextZoom(100);
        settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        settings.setAllowFileAccess(false);
        settings.setAllowContentAccess(false);
        settings.setAllowFileAccessFromFileURLs(false);
        settings.setAllowUniversalAccessFromFileURLs(false);
        settings.setGeolocationEnabled(false);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            settings.setSafeBrowsingEnabled(false);
            webView.setRendererPriorityPolicy(
                WebView.RENDERER_PRIORITY_IMPORTANT, true);
        }
        try {
            CookieManager.getInstance().setAcceptCookie(true);
            CookieManager.getInstance().setAcceptThirdPartyCookies(webView, false);
        } catch (Throwable ignored) {
        }
        webView.setWebViewClient(new OpenCodeWebViewClient());
        webView.setWebChromeClient(new OpenCodeWebChromeClient());
        webView.setDownloadListener(new DownloadListener() {
            @Override
            public void onDownloadStart(String url, String userAgent, String contentDisposition,
                                        String mimeType, long contentLength) {
                openExternalUrl(url);
            }
        });
        return webView;
    }

    private void openExternalUrl(String url) {
        if (url == null) return;
        try {
            Uri uri = Uri.parse(url);
            String scheme = uri.getScheme();
            if (!"https".equals(scheme) && !"http".equals(scheme)
                    && !"mailto".equals(scheme))
                return;
            Intent intent = new Intent(Intent.ACTION_VIEW, uri);
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            startActivity(intent);
        } catch (Throwable t) {
            showToast("No app can open this link", false);
        }
    }

    /** Build the full-screen web overlay (hidden until installed). */
    private void setupOpenCodeWebOverlay() {
        RelativeLayout root = findViewById(R.id.activity_termux_root_relative_layout);
        if (root == null) return;

        mWebOverlay = new FrameLayout(this);
        mWebOverlay.setBackgroundColor(0xFF000000);
        mWebOverlay.setVisibility(View.GONE);
        root.addView(mWebOverlay, new RelativeLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        mWebView = createOpenCodeWebView();
        try {
            android.content.SharedPreferences prefs =
                getSharedPreferences(WEB_PAIR_PREFS, Context.MODE_PRIVATE);
            if (prefs.getInt("app_version_code", 0) != 2601) {
                // App upgraded: drop HTTP cache so a stale SPA /
                // service worker from the old version cannot pair
                // against the new backend. localStorage (sign-in
                // token) is NOT touched by clearCache.
                mWebView.clearCache(true);
                prefs.edit().putInt("app_version_code", 2601).apply();
            }
        } catch (Throwable ignored) {
        }
        mWebOverlay.addView(mWebView, new FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        mWebLoadingOverlay = buildWebLoadingOverlay();
        mWebOverlay.addView(mWebLoadingOverlay, new FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        if (mWebSavedState != null) {
            // Restore is never trusted as "ready": the DOM probe
            // must re-verify before the overlay lifts (a saved
            // error page must not resurrect as the app).
            try {
                if (webReadyFile().isFile()) {
                    mWebView.restoreState(mWebSavedState);
                    String restored = mWebView.getUrl();
                    if (isLocalWebUrl(restored) && !isPairUrl(restored)) {
                        mWebLoadedUrl = restored;
                        mWebRootUrl = readWebUrl();
                        mWebReadyHash = sha256Hex(
                            String.valueOf(readWebStateFile("web-ready")));
                        mWebLoadInFlight = true;
                        mWebLoadStartedMs = System.currentTimeMillis();
                        scheduleConnectCheck(0);
                    }
                }
            } catch (Throwable ignored) {
            }
            mWebSavedState = null;
        }
    }

    /**
     * Poll install/server state. Covered: every 500ms. Revealed:
     * every 2s (plus the DOM monitor probe). A fresh pair link is
     * loaded only when the page needs pairing — never over a
     * confirmed working page, so the backend's 4-minute pair
     * refresh cannot reload the app under the user.
     */
    private void pollOpenCodeWeb() {
        if (mWebOverlay == null || mWebView == null || mIsInvalidState) return;
        boolean installed = new File(webStateDir(), "installed").isFile();
        if (!installed) {
            if (mWebMode) hideWebOverlay();
            return;
        }
        if (!mWebMode) showWebOverlay();

        String url = readWebUrl();
        String readyText = readWebStateFile("web-ready");
        String readyHash = readyText == null ? null : sha256Hex(readyText);
        String pairUrl = readWebPairUrl();
        String pairHash = pairUrl == null ? null : sha256Hex(pairUrl);
        long now = System.currentTimeMillis();

        if (readyHash == null || url == null) {
            // Server (re)starting. Grace period for a confirmed
            // page: one health flap must not cover working UI.
            if (mWebPageReady && mWebReadyGoneSinceMs == 0)
                mWebReadyGoneSinceMs = now;
            if (!mWebPageReady || now - mWebReadyGoneSinceMs > 12000) {
                if (mWebPageReady || mWebLoadInFlight) {
                    mWebPageReady = false;
                    mWebLoadInFlight = false;
                    mWebPairInFlight = false;
                    mWebCheckGeneration++;
                    try { mWebView.stopLoading(); } catch (Throwable ignored) {}
                }
                mWebReadyHash = null;
                showWebLoading("Starting server",
                    "Starting the on-device OpenCode server", 0);
            }
            return;
        }
        mWebReadyGoneSinceMs = 0;
        mWebRootUrl = url;

        // OpenCode version changed under a cached SPA: drop the
        // HTTP cache (never localStorage — the pair token lives
        // there) and reload once.
        String version = readWebReadyField("version");
        if (version != null && mWebServerVersion != null
                && !version.equals(mWebServerVersion) && mWebPageReady) {
            mWebServerVersion = version;
            mWebReadyHash = readyHash;
            try { mWebView.clearCache(true); } catch (Throwable ignored) {}
            mWebPageReady = false;
            loadWebUrl(url);
            return;
        }
        if (version != null) mWebServerVersion = version;

        boolean serverRestarted = !readyHash.equals(mWebReadyHash);
        boolean freshPair = pairUrl != null
            && !pairHash.equals(mWebPairAttemptedHash)
            && !pairHash.equals(pairedPairHash());

        boolean loadStuck = mWebLoadInFlight
            && now - mWebLoadStartedMs > 90000;
        if (mWebAwaitingPair) {
            if (freshPair && (!mWebLoadInFlight || loadStuck)) {
                mWebReadyHash = readyHash;
                mWebAwaitingPair = false;
                loadPairUrl(pairUrl, pairHash);
            } else {
                showWebLoading("Pairing automatically",
                    "Connecting this app to your local OpenCode server", 1);
                // Escalate: pair request, then restart request,
                // then native error card. Never an infinite spinner.
                long waited = now - mWebAwaitingPairSinceMs;
                if (waited > 20000 && mWebRepairStage < 1) {
                    mWebRepairStage = 1;
                    requestWebRepair("pair");
                } else if (waited > 45000 && mWebRepairStage < 2) {
                    mWebRepairStage = 2;
                    requestWebRepair("restart");
                } else if (waited > 90000) {
                    showWebNativeError();
                }
            }
            return;
        }

        if (mWebPageReady) {
            // Confirmed working page: ignore pair refreshes and
            // ready-file churn. The DOM monitor watches for decay.
            mWebReadyHash = readyHash;
            return;
        }

        if (mWebLoadInFlight && !loadStuck) {
            // H1: a fresh pair / ready churn must never restart an
            // in-flight SPA boot (cold WASM compile can take a
            // while); the pair stays on disk for when this load
            // resolves bad or unknown past its deadline.
            return;
        }
        if (freshPair) {
            mWebReadyHash = readyHash;
            mWebAuthAttempts = 0;
            mWebRetryDelayMs = 1000;
            loadPairUrl(pairUrl, pairHash);
            return;
        }
        if (serverRestarted || !mWebLoadInFlight || loadStuck) {
            mWebReadyHash = readyHash;
            mWebAuthAttempts = 0;
            mWebRetryDelayMs = 1000;
            loadWebUrl(url);
        }
    }

    private void loadPairUrl(String pairUrl, String pairHash) {
        mWebPairAttemptedHash = pairHash;
        mWebPairInFlight = true;
        // Force a real document load: a fragment-only (#pair=)
        // navigation over the existing SPA document does NOT
        // rerun boot.js, so the code would never redeem and
        // pairing would loop forever (v2.6.0 device report).
        // A unique boot query makes WebView load the document.
        String nonce = pairHash != null && pairHash.length() > 8
            ? pairHash.substring(0, 8)
            : String.valueOf(System.currentTimeMillis());
        String url = pairUrl;
        int hashIdx = url.indexOf('#');
        String base = hashIdx >= 0 ? url.substring(0, hashIdx) : url;
        String frag = hashIdx >= 0 ? url.substring(hashIdx) : "";
        base += (base.contains("?") ? "&boot=" : "?boot=") + nonce;
        loadWebUrl(base + frag);
    }

    private void loadWebUrl(String url) {
        if (isPairUrl(url))
            loadWebUrl(url, "Pairing automatically",
                "Connecting this app to your local OpenCode server", 1);
        else
            loadWebUrl(url, "Loading OpenCode", "Opening your workspace", 2);
    }

    private void loadWebUrl(String url, String stage, String subStage, int step) {
        if (mWebView == null || url == null || !isLocalWebUrl(url)) return;
        String current = mWebView.getUrl();
        if (isLocalWebUrl(current) && !url.contains("boot=")) {
            // Recovery reload over a loaded document: unique query
            // so WebView really reloads instead of fragment-nav.
            url += (url.contains("?") ? "&boot=" : "?boot=")
                + System.currentTimeMillis();
        }
        mWebPageReady = false;
        mWebMainFrameError = false;
        mWebLoadInFlight = true;
        mWebLoadStartedMs = System.currentTimeMillis();
        mWebLoadedUrl = url;
        mWebCheckGeneration++;
        mWebUnknownSinceMs = 0;
        mWebGoodProbes = 0;
        mWebBadProbes = 0;
        mWebMonitorUnknownProbes = 0;
        mWebHandler.removeCallbacks(mWebRetryRunnable);
        if (mWebRetryButton != null) mWebRetryButton.setVisibility(View.GONE);
        showWebLoading(stage, subStage, step);
        // Pre-emptive Basic auth only to the pinned origin.
        String password = readWebStateFile("web-password");
        if (password != null) {
            String basic = android.util.Base64.encodeToString(
                ("opencode:" + password).getBytes(java.nio.charset.StandardCharsets.UTF_8),
                android.util.Base64.NO_WRAP);
            Map<String, String> headers = new HashMap<>();
            headers.put("Authorization", "Basic " + basic);
            mWebView.loadUrl(url, headers);
        } else {
            mWebView.loadUrl(url);
        }
    }

    private void showWebOverlay() {
        mWebMode = true;
        mWebOverlay.setVisibility(View.VISIBLE);
        ViewPager toolbar = getTerminalToolbarViewPager();
        if (toolbar != null) toolbar.setVisibility(View.GONE);
        hideSoftKeyboard();
        try {
            getWindow().setSoftInputMode(
                WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
                    | WindowManager.LayoutParams.SOFT_INPUT_STATE_UNSPECIFIED);
        } catch (Throwable ignored) {
        }
        if (!mWebPageReady)
            showWebLoading("Starting server",
                "Starting the on-device OpenCode server", 0);
        else if (mWebLoadingOverlay != null) {
            mWebLoadingOverlay.setVisibility(View.GONE);
            stopWebLoadingAnimations();
        }
        if (mWebView != null) mWebView.requestFocus();
    }

    private void hideWebOverlay() {
        mWebMode = false;
        if (mWebOverlay != null) mWebOverlay.setVisibility(View.GONE);
        stopWebLoadingAnimations();
        restoreTerminalToolbarVisibility();
        if (mTerminalView != null) mTerminalView.requestFocus();
    }

    private void restoreTerminalToolbarVisibility() {
        ViewPager toolbar = getTerminalToolbarViewPager();
        if (toolbar != null && mPreferences != null)
            toolbar.setVisibility(mPreferences.shouldShowTerminalToolbar()
                ? View.VISIBLE : View.GONE);
    }

    private void hideSoftKeyboard() {
        try {
            InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
            View focus = getCurrentFocus();
            if (imm != null && focus != null)
                imm.hideSoftInputFromWindow(focus.getWindowToken(), 0);
        } catch (Throwable ignored) {
        }
    }

    private void showWebLoading(String text, String subText, int step) {
        if (mWebLoadingOverlay == null) return;
        boolean wasVisible =
            mWebLoadingOverlay.getVisibility() == View.VISIBLE;
        if (!wasVisible) {
            mWebCoveredSinceMs = System.currentTimeMillis();
            mWebLoadingOverlay.setAlpha(1f);
            mWebLoadingOverlay.setVisibility(View.VISIBLE);
            if (mWebRetryButton != null
                    && System.currentTimeMillis() - mWebCoveredSinceMs < 45000)
                mWebRetryButton.setVisibility(View.GONE);
        }
        // Dedupe: the poll loop calls this repeatedly; identical
        // text must not restart animations or shift layout.
        if (mWebLoadingText != null
                && !text.equals(mWebLoadingText.getText().toString()))
            mWebLoadingText.setText(text);
        long coveredFor = System.currentTimeMillis() - mWebCoveredSinceMs;
        String effectiveSub = subText;
        if (coveredFor > 20000 && coveredFor <= 45000)
            effectiveSub = "Still starting — first launch can take a moment";
        if (mWebLoadingSubText != null && effectiveSub != null
                && !effectiveSub.equals(mWebLoadingSubText.getText().toString()))
            mWebLoadingSubText.setText(effectiveSub);
        if (mWebRetryButton != null && coveredFor > 45000
                && mWebRetryButton.getVisibility() != View.VISIBLE)
            mWebRetryButton.setVisibility(View.VISIBLE);
        setWebStep(step);
        startWebLoadingAnimations();
    }

    private void showWebNativeError() {
        showWebLoading("Couldn't connect",
            "The local server isn't answering. Retry, or run "
                + "opencode-web logs in the terminal.", 1);
        if (mWebRetryButton != null)
            mWebRetryButton.setVisibility(View.VISIBLE);
    }

    private void onWebRetryTapped() {
        mWebRepairStage = 0;
        mWebAwaitingPair = false;
        mWebPageReady = false;
        mWebLoadInFlight = false;
        mWebPairAttemptedHash = null;
        mWebCoveredSinceMs = System.currentTimeMillis();
        if (mWebRetryButton != null) mWebRetryButton.setVisibility(View.GONE);
        requestWebRepair("restart");
        showWebLoading("Starting server",
            "Restarting the on-device OpenCode server", 0);
        mWebHandler.removeCallbacks(mWebPollRunnable);
        mWebHandler.post(mWebPollRunnable);
    }

    /** Positive proof the real app rendered: lift the overlay with
     *  a fade, persist pairing, drop the one-time pair file. */
    private void onWebPageConfirmed() {
        boolean wasReady = mWebPageReady;
        mWebPageReady = true;
        mWebLoadInFlight = false;
        mWebPairInFlight = false;
        mWebAwaitingPair = false;
        mWebRepairStage = 0;
        mWebBadProbes = 0;
        mWebAuthAttempts = 0;
        mWebRetryDelayMs = 1000;
        mWebConfirmedAtMs = System.currentTimeMillis();
        if (pairUnconfirmed()) markPaired(mWebPairAttemptedHash);
        try {
            File pairFile = new File(webStateDir(), "web-pair-url");
            //noinspection ResultOfMethodCallIgnored
            pairFile.delete();
        } catch (Throwable ignored) {
        }
        try { CookieManager.getInstance().flush(); } catch (Throwable ignored) {}
        if (!wasReady && mWebView != null) {
            try { mWebView.clearHistory(); } catch (Throwable ignored) {}
        }
        if (mWebLoadingOverlay != null
                && mWebLoadingOverlay.getVisibility() == View.VISIBLE) {
            stopWebLoadingAnimations();
            if (webReducedMotion()) {
                mWebLoadingOverlay.setVisibility(View.GONE);
            } else {
                mWebLoadingOverlay.animate().alpha(0f).setDuration(260)
                    .withEndAction(() -> {
                        if (mWebLoadingOverlay != null) {
                            mWebLoadingOverlay.setVisibility(View.GONE);
                            mWebLoadingOverlay.setAlpha(1f);
                        }
                    }).start();
            }
        }
        scheduleWebMonitor();
    }

    /** Bad page (connect / no-server / error): never show it.
     *  Cover, then run the repair ladder. */
    private void onWebBadPageSeen(String reason) {
        if (mWebPaused) return;
        boolean wasReady = mWebPageReady;
        mWebPageReady = false;
        mWebLoadInFlight = false;
        mWebPairInFlight = false;
        mWebCheckGeneration++;
        if (!mWebAwaitingPair) {
            mWebAwaitingPair = true;
            mWebAwaitingPairSinceMs = System.currentTimeMillis();
            mWebRepairStage = 0;
        }
        showWebLoading("Pairing automatically",
            "Connecting this app to your local OpenCode server", 1);
        // Fresh pair first; if we just paired and it still failed,
        // escalate to a server restart.
        long sinceConfirm = System.currentTimeMillis() - mWebConfirmedAtMs;
        if (wasReady && sinceConfirm < 30000 && mWebRepairStage < 2) {
            mWebRepairStage = 2;
            requestWebRepair("restart");
        } else {
            if (mWebRepairStage < 1) mWebRepairStage = 1;
            requestWebRepair("pair");
        }
        mWebHandler.removeCallbacks(mWebPollRunnable);
        mWebHandler.post(mWebPollRunnable);
    }

    // DOM probe: bad markers are the exact failure pages; good
    // requires the stored sign-in token plus app-shell evidence.
    // Unknown is never "ok" (that fail-open revealed the error
    // page in v2.5.0).
    private static final String WEB_PROBE_JS =
        "(function(){try{"
        + "var t=(document.body&&document.body.innerText)||'';"
        + "var bad=['No OpenCode server found','Connect to a server',"
        + "'Couldn\\'t load mobile navigation','serve --service',"
        + "'Start OpenCode Desktop','Paste pairing link'];"
        + "for(var i=0;i<bad.length;i++){if(t.indexOf(bad[i])>=0)return 'bad';}"
        + "var tok=null;try{tok=localStorage.getItem('opencode-rune.signin');}catch(e){}"
        + "if(!tok||tok.indexOf('127.0.0.1:4096')<0)tok=null;"
        + "var shell=document.querySelector('textarea,[contenteditable=\"true\"]')!==null"
        + "||t.indexOf('opencodefiles')>=0||t.indexOf('New session')>=0;"
        + "if(tok&&shell)return 'good';"
        + "return 'unknown';"
        + "}catch(e){return 'unknown';}})()";

    private void probeWebDom(final int generation, final boolean monitor) {
        final WebView view = mWebView;
        if (view == null) return;
        if (mWebPaused) return;
        String current = view.getUrl();
        if (!isLocalWebUrl(current)) {
            if (monitor) {
                if (++mWebMonitorUnknownProbes >= 3)
                    onWebBadPageSeen("non-local");
                else scheduleWebMonitor();
            } else {
                long now = System.currentTimeMillis();
                if (mWebUnknownSinceMs == 0) mWebUnknownSinceMs = now;
                if (now - mWebUnknownSinceMs > 75000)
                    onWebBadPageSeen("non-local");
                else scheduleConnectCheck(1);
            }
            return;
        }
        if (isConnectEndpointUrl(current)) {
            // Never a legitimate revealed state, monitor included.
            onWebBadPageSeen("connect-endpoint");
            return;
        }
        try {
            view.evaluateJavascript(WEB_PROBE_JS, value -> {
                if (generation != mWebCheckGeneration || view != mWebView)
                    return;
                if (value != null && value.contains("bad")) {
                    mWebBadProbes++;
                    // Monitor: two consecutive bad probes re-cover
                    // (a transient toast must not). Covered: one
                    // bad probe is enough to start repair.
                    if (!monitor || mWebBadProbes >= 2)
                        onWebBadPageSeen("dom");
                    else
                        scheduleWebMonitor();
                } else if (value != null && value.contains("good")) {
                    mWebBadProbes = 0;
                    mWebMonitorUnknownProbes = 0;
                    mWebGoodProbes++;
                    if (monitor) {
                        scheduleWebMonitor();
                    } else if (mWebGoodProbes >= 2) {
                        onWebPageConfirmed();
                    } else {
                        scheduleConnectCheck(1);
                    }
                } else {
                    mWebGoodProbes = 0;
                    if (monitor) {
                        if (++mWebMonitorUnknownProbes >= 3)
                            onWebBadPageSeen("monitor-unknown");
                        else scheduleWebMonitor();
                    } else {
                        long now = System.currentTimeMillis();
                        if (mWebUnknownSinceMs == 0) mWebUnknownSinceMs = now;
                        if (now - mWebUnknownSinceMs > 75000) {
                            // Stuck unknown (WASM still compiling or
                            // token missing): repair pair, keep cover.
                            mWebUnknownSinceMs = now;
                            onWebBadPageSeen("unknown");
                        } else {
                            scheduleConnectCheck(1);
                        }
                    }
                }
            });
        } catch (Throwable t) {
            if (!monitor) scheduleConnectCheck(1);
            else scheduleWebMonitor();
        }
    }

    private void scheduleConnectCheck(final int attempt) {
        final int generation = mWebCheckGeneration;
        mWebHandler.postDelayed(() -> {
            if (generation != mWebCheckGeneration || mWebPageReady
                    || mWebMainFrameError || mWebAwaitingPair || mWebPaused)
                return;
            probeWebDom(generation, false);
        }, attempt == 0 ? 350 : 900);
    }

    private final Runnable mWebMonitorRunnable = new Runnable() {
        @Override public void run() {
            if (!mWebMode || !mWebPageReady || mWebView == null) return;
            probeWebDom(mWebCheckGeneration, true);
        }
    };

    private void scheduleWebMonitor() {
        mWebHandler.removeCallbacks(mWebMonitorRunnable);
        if (mWebMode && mWebPageReady)
            mWebHandler.postDelayed(mWebMonitorRunnable, 4000);
    }

    private void scheduleWebRetry() {
        mWebHandler.removeCallbacks(mWebRetryRunnable);
        mWebHandler.postDelayed(mWebRetryRunnable, mWebRetryDelayMs);
        mWebRetryDelayMs = Math.min(mWebRetryDelayMs * 2, 4000);
    }

    private void onWebMainFrameFailure() {
        mWebPageReady = false;
        mWebLoadInFlight = false;
        mWebMainFrameError = true;
        mWebCheckGeneration++;
        if (mWebPairInFlight)
            showWebLoading("Pairing automatically",
                "Connecting this app to your local OpenCode server", 1);
        else
            showWebLoading("Loading OpenCode", "Opening your workspace", 2);
        try { if (mWebView != null) mWebView.stopLoading(); }
        catch (Throwable ignored) {}
        // Server may have died: ask for a restart if retries fail.
        requestWebRepair("restart");
        scheduleWebRetry();
    }

    private class OpenCodeWebViewClient extends WebViewClient {
        @Override
        public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
            Uri uri = request.getUrl();
            String url = uri == null ? null : uri.toString();
            if (isLocalWebUrl(url)) return false;
            openExternalUrl(url);
            return true;
        }

        @Override
        public void onReceivedHttpAuthRequest(WebView view, HttpAuthHandler handler,
                                              String host, String realm) {
            // Password only ever to the pinned origin.
            if (!"127.0.0.1".equals(host)) {
                handler.cancel();
                return;
            }
            String password = readWebStateFile("web-password");
            if (password != null && mWebAuthAttempts < 3) {
                mWebAuthAttempts++;
                handler.proceed("opencode", password);
            } else {
                handler.cancel();
                onWebBadPageSeen("auth");
            }
        }

        @Override
        public void onReceivedSslError(WebView view, SslErrorHandler handler,
                                       android.net.http.SslError error) {
            handler.cancel();
        }

        @Override
        public void onReceivedError(WebView view, WebResourceRequest request,
                                    WebResourceError error) {
            if (request != null && request.isForMainFrame()) {
                // ERR_ABORTED (-3) is usually our own stopLoading.
                if (error != null && error.getErrorCode() == -3) return;
                onWebMainFrameFailure();
            }
        }

        @Override
        public void onReceivedHttpError(WebView view, WebResourceRequest request,
                                        WebResourceResponse errorResponse) {
            if (request != null && request.isForMainFrame()
                    && errorResponse != null && errorResponse.getStatusCode() >= 500)
                onWebMainFrameFailure();
        }

        @Override
        public void onPageStarted(WebView view, String url, android.graphics.Bitmap favicon) {
            if (isLocalWebUrl(url) && !mWebPageReady) {
                mWebLoadInFlight = true;
                mWebMainFrameError = false;
                mWebGoodProbes = 0;
                if (isPairUrl(url) || mWebPairInFlight)
                    showWebLoading("Pairing automatically",
                        "Connecting this app to your local OpenCode server", 1);
                else
                    showWebLoading("Loading OpenCode", "Opening your workspace", 2);
            }
        }

        @Override
        public void onPageFinished(WebView view, String url) {
            if (url == null || !isLocalWebUrl(url) || mWebMainFrameError) return;
            try { CookieManager.getInstance().flush(); }
            catch (Throwable ignored) {}
            if (mWebPageReady) {
                scheduleWebMonitor();
                return;
            }
            if (isPairUrl(url) || mWebPairInFlight)
                showWebLoading("Pairing automatically",
                    "Connecting this app to your local OpenCode server", 1);
            else
                showWebLoading("Loading OpenCode", "Opening your workspace", 2);
            scheduleConnectCheck(0);
        }

        @Override
        public boolean onRenderProcessGone(WebView view,
                                           android.webkit.RenderProcessGoneDetail detail) {
            try {
                if (mWebFileChooserCallback != null) {
                    mWebFileChooserCallback.onReceiveValue(null);
                    mWebFileChooserCallback = null;
                }
                ViewGroup parent = (ViewGroup) view.getParent();
                int index = parent != null ? parent.indexOfChild(view) : -1;
                if (parent != null) parent.removeView(view);
                try { view.destroy(); } catch (Throwable ignored) {}
                mWebView = createOpenCodeWebView();
                if (mWebOverlay != null)
                    mWebOverlay.addView(mWebView, index >= 0 ? index : 0,
                        new FrameLayout.LayoutParams(
                            ViewGroup.LayoutParams.MATCH_PARENT,
                            ViewGroup.LayoutParams.MATCH_PARENT));
                mWebPageReady = false;
                mWebLoadInFlight = false;
                mWebPairInFlight = false;
                mWebAwaitingPair = false;
                mWebPairAttemptedHash = null;
                mWebReadyHash = null;
                mWebCheckGeneration++;
                showWebLoading("Loading OpenCode", "Opening your workspace", 2);
                mWebHandler.removeCallbacks(mWebPollRunnable);
                mWebHandler.post(mWebPollRunnable);
            } catch (Throwable ignored) {
            }
            return true;
        }
    }

    private class OpenCodeWebChromeClient extends WebChromeClient {
        @Override
        public boolean onShowFileChooser(WebView webView,
                                         ValueCallback<Uri[]> filePathCallback,
                                         FileChooserParams fileChooserParams) {
            if (mWebFileChooserCallback != null)
                mWebFileChooserCallback.onReceiveValue(null);
            mWebFileChooserCallback = filePathCallback;
            Intent intent = new Intent(Intent.ACTION_GET_CONTENT);
            intent.addCategory(Intent.CATEGORY_OPENABLE);
            String[] acceptTypes = fileChooserParams != null
                ? fileChooserParams.getAcceptTypes() : null;
            if (acceptTypes != null && acceptTypes.length == 1
                    && acceptTypes[0] != null && acceptTypes[0].contains("/"))
                intent.setType(acceptTypes[0]);
            else
                intent.setType("*/*");
            if (fileChooserParams != null
                    && fileChooserParams.getMode() == FileChooserParams.MODE_OPEN_MULTIPLE)
                intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
            try {
                startActivityForResult(
                    Intent.createChooser(intent, "Choose file"), WEB_FILE_CHOOSER_REQUEST);
                return true;
            } catch (Throwable t) {
                mWebFileChooserCallback = null;
                return false;
            }
        }
        // JS alert/confirm/prompt: default WebChromeClient handling.
    }

    @Override
    public void onCreateContextMenu(ContextMenu menu, View v, ContextMenuInfo menuInfo) {
        TerminalSession currentSession = getCurrentSession();
        if (currentSession == null) return;

        boolean autoFillEnabled = mTerminalView.isAutoFillEnabled();

        menu.add(Menu.NONE, CONTEXT_MENU_SELECT_URL_ID, Menu.NONE, R.string.action_select_url);
        menu.add(Menu.NONE, CONTEXT_MENU_SHARE_TRANSCRIPT_ID, Menu.NONE, R.string.action_share_transcript);
        if (!DataUtils.isNullOrEmpty(mTerminalView.getStoredSelectedText()))
            menu.add(Menu.NONE, CONTEXT_MENU_SHARE_SELECTED_TEXT, Menu.NONE, R.string.action_share_selected_text);
        if (autoFillEnabled)
            menu.add(Menu.NONE, CONTEXT_MENU_AUTOFILL_USERNAME, Menu.NONE, R.string.action_autofill_username);
        if (autoFillEnabled)
            menu.add(Menu.NONE, CONTEXT_MENU_AUTOFILL_PASSWORD, Menu.NONE, R.string.action_autofill_password);
        menu.add(Menu.NONE, CONTEXT_MENU_RESET_TERMINAL_ID, Menu.NONE, R.string.action_reset_terminal);
        menu.add(Menu.NONE, CONTEXT_MENU_KILL_PROCESS_ID, Menu.NONE, getResources().getString(R.string.action_kill_process, getCurrentSession().getPid())).setEnabled(currentSession.isRunning());
        menu.add(Menu.NONE, CONTEXT_MENU_STYLING_ID, Menu.NONE, R.string.action_style_terminal);
        menu.add(Menu.NONE, CONTEXT_MENU_TOGGLE_KEEP_SCREEN_ON, Menu.NONE, R.string.action_toggle_keep_screen_on).setCheckable(true).setChecked(mPreferences.shouldKeepScreenOn());
        menu.add(Menu.NONE, CONTEXT_MENU_HELP_ID, Menu.NONE, R.string.action_open_help);
        menu.add(Menu.NONE, CONTEXT_MENU_SETTINGS_ID, Menu.NONE, R.string.action_open_settings);
        menu.add(Menu.NONE, CONTEXT_MENU_REPORT_ID, Menu.NONE, R.string.action_report_issue);
    }

    /** Hook system menu to show context menu instead. */
    @Override
    public boolean onCreateOptionsMenu(Menu menu) {
        mTerminalView.showContextMenu();
        return false;
    }

    @Override
    public boolean onContextItemSelected(MenuItem item) {
        TerminalSession session = getCurrentSession();

        switch (item.getItemId()) {
            case CONTEXT_MENU_SELECT_URL_ID:
                mTermuxTerminalViewClient.showUrlSelection();
                return true;
            case CONTEXT_MENU_SHARE_TRANSCRIPT_ID:
                mTermuxTerminalViewClient.shareSessionTranscript();
                return true;
            case CONTEXT_MENU_SHARE_SELECTED_TEXT:
                mTermuxTerminalViewClient.shareSelectedText();
                return true;
            case CONTEXT_MENU_AUTOFILL_USERNAME:
                mTerminalView.requestAutoFillUsername();
                return true;
            case CONTEXT_MENU_AUTOFILL_PASSWORD:
                mTerminalView.requestAutoFillPassword();
                return true;
            case CONTEXT_MENU_RESET_TERMINAL_ID:
                onResetTerminalSession(session);
                return true;
            case CONTEXT_MENU_KILL_PROCESS_ID:
                showKillSessionDialog(session);
                return true;
            case CONTEXT_MENU_STYLING_ID:
                showStylingDialog();
                return true;
            case CONTEXT_MENU_TOGGLE_KEEP_SCREEN_ON:
                toggleKeepScreenOn();
                return true;
            case CONTEXT_MENU_HELP_ID:
                ActivityUtils.startActivity(this, new Intent(this, HelpActivity.class));
                return true;
            case CONTEXT_MENU_SETTINGS_ID:
                ActivityUtils.startActivity(this, new Intent(this, SettingsActivity.class));
                return true;
            case CONTEXT_MENU_REPORT_ID:
                mTermuxTerminalViewClient.reportIssueFromTranscript();
                return true;
            default:
                return super.onContextItemSelected(item);
        }
    }

    @Override
    public void onContextMenuClosed(Menu menu) {
        super.onContextMenuClosed(menu);
        // onContextMenuClosed() is triggered twice if back button is pressed to dismiss instead of tap for some reason
        mTerminalView.onContextMenuClosed(menu);
    }

    private void showKillSessionDialog(TerminalSession session) {
        if (session == null) return;

        try {
            final AlertDialog.Builder b = new AlertDialog.Builder(this);
            b.setIcon(android.R.drawable.ic_dialog_alert);
            b.setMessage(R.string.title_confirm_kill_process);
            b.setPositiveButton(android.R.string.yes, (dialog, id) -> {
                dialog.dismiss();
                session.finishIfRunning();
            });
            b.setNegativeButton(android.R.string.no, null);
            b.show();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "showKillSessionDialog failed: " + t);
        }
    }

    private void onResetTerminalSession(TerminalSession session) {
        if (session != null) {
            session.reset();
            showToast(getResources().getString(R.string.msg_terminal_reset), true);

            if (mTermuxTerminalSessionActivityClient != null)
                mTermuxTerminalSessionActivityClient.onResetTerminalSession();
        }
    }

    private void showStylingDialog() {
        Intent stylingIntent = new Intent();
        stylingIntent.setClassName(TermuxConstants.TERMUX_STYLING_PACKAGE_NAME, TermuxConstants.TERMUX_STYLING_APP.TERMUX_STYLING_ACTIVITY_NAME);
        try {
            startActivity(stylingIntent);
        } catch (ActivityNotFoundException | IllegalArgumentException e) {
            // The startActivity() call is not documented to throw IllegalArgumentException.
            // However, crash reporting shows that it sometimes does, so catch it here.
            try {
                new AlertDialog.Builder(this).setMessage(getString(R.string.error_styling_not_installed))
                    .setPositiveButton(R.string.action_styling_install,
                        (dialog, which) -> ActivityUtils.startActivity(this, new Intent(Intent.ACTION_VIEW, Uri.parse(TermuxConstants.TERMUX_STYLING_FDROID_PACKAGE_URL))))
                    .setNegativeButton(android.R.string.cancel, null).show();
            } catch (Throwable t) {
                Logger.logError(LOG_TAG, "showStylingDialog failed: " + t);
            }
        }
    }
    private void toggleKeepScreenOn() {
        if (mTerminalView.getKeepScreenOn()) {
            mTerminalView.setKeepScreenOn(false);
            mPreferences.setKeepScreenOn(false);
        } else {
            mTerminalView.setKeepScreenOn(true);
            mPreferences.setKeepScreenOn(true);
        }
    }



    /**
     * For processes to access primary external storage (/sdcard, /storage/emulated/0, ~/storage/shared),
     * termux needs to be granted legacy WRITE_EXTERNAL_STORAGE or MANAGE_EXTERNAL_STORAGE permissions
     * if targeting targetSdkVersion 30 (android 11) and running on sdk 30 (android 11) and higher.
     */
    public void requestStoragePermission(boolean isPermissionCallback) {
        // UI thread: requestPermissions/toasts must not run on a bare
        // background thread. PermissionUtils itself is non-blocking and
        // setupStorageSymlinks spawns its own thread.
        runOnUiThread(() -> {
            try {
                // Do not ask for permission again
                int requestCode = isPermissionCallback ? -1 : PermissionUtils.REQUEST_GRANT_STORAGE_PERMISSION;

                // If permission is granted, then also setup storage symlinks.
                if (PermissionUtils.checkAndRequestLegacyOrManageExternalStoragePermission(
                    TermuxActivity.this, requestCode, !isPermissionCallback)) {
                    if (isPermissionCallback)
                        Logger.logInfoAndShowToast(TermuxActivity.this, LOG_TAG,
                            getString(com.termux.shared.R.string.msg_storage_permission_granted_on_request));

                    TermuxInstaller.setupStorageSymlinks(TermuxActivity.this);
                } else {
                    if (isPermissionCallback)
                        Logger.logInfoAndShowToast(TermuxActivity.this, LOG_TAG,
                            getString(com.termux.shared.R.string.msg_storage_permission_not_granted_on_request));
                }
            } catch (Throwable t) {
                Logger.logError(LOG_TAG, "requestStoragePermission failed: " + t);
            }
        });
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, @Nullable Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        Logger.logVerbose(LOG_TAG, "onActivityResult: requestCode: " + requestCode + ", resultCode: "  + resultCode + ", data: "  + IntentUtils.getIntentString(data));
        if (requestCode == WEB_FILE_CHOOSER_REQUEST) {
            ValueCallback<Uri[]> callback = mWebFileChooserCallback;
            mWebFileChooserCallback = null;
            if (callback != null) {
                Uri[] result = null;
                if (resultCode == RESULT_OK && data != null) {
                    if (data.getClipData() != null && data.getClipData().getItemCount() > 0) {
                        List<Uri> uris = new ArrayList<>();
                        for (int i = 0; i < data.getClipData().getItemCount(); i++)
                            uris.add(data.getClipData().getItemAt(i).getUri());
                        result = uris.toArray(new Uri[0]);
                    } else if (data.getData() != null) {
                        result = new Uri[]{data.getData()};
                    }
                }
                callback.onReceiveValue(result);
            }
            return;
        }
        if (requestCode == PermissionUtils.REQUEST_GRANT_STORAGE_PERMISSION) {
            requestStoragePermission(true);
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, @NonNull String[] permissions, @NonNull int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        Logger.logVerbose(LOG_TAG, "onRequestPermissionsResult: requestCode: " + requestCode + ", permissions: "  + Arrays.toString(permissions) + ", grantResults: "  + Arrays.toString(grantResults));
        if (requestCode == PermissionUtils.REQUEST_GRANT_STORAGE_PERMISSION) {
            requestStoragePermission(true);
        }
    }



    public int getNavBarHeight() {
        return mNavBarHeight;
    }

    public TermuxActivityRootView getTermuxActivityRootView() {
        return mTermuxActivityRootView;
    }

    public View getTermuxActivityBottomSpaceView() {
        return mTermuxActivityBottomSpaceView;
    }

    public ExtraKeysView getExtraKeysView() {
        return mExtraKeysView;
    }

    public TermuxTerminalExtraKeys getTermuxTerminalExtraKeys() {
        return mTermuxTerminalExtraKeys;
    }

    public void setExtraKeysView(ExtraKeysView extraKeysView) {
        mExtraKeysView = extraKeysView;
        styleExtraKeysView();
    }

    public DrawerLayout getDrawer() {
        try {
            return (DrawerLayout) findViewById(R.id.drawer_layout);
        } catch (Throwable t) {
            return null;
        }
    }


    public ViewPager getTerminalToolbarViewPager() {
        return (ViewPager) findViewById(R.id.terminal_toolbar_view_pager);
    }

    public float getTerminalToolbarDefaultHeight() {
        return mTerminalToolbarDefaultHeight;
    }

    public boolean isTerminalViewSelected() {
        ViewPager pager = getTerminalToolbarViewPager();
        return pager == null || pager.getCurrentItem() == 0;
    }

    public boolean isTerminalToolbarTextInputViewSelected() {
        ViewPager pager = getTerminalToolbarViewPager();
        return pager != null && pager.getCurrentItem() == 1;
    }


    public void termuxSessionListNotifyUpdated() {
        if (mTermuxSessionListViewController != null)
            mTermuxSessionListViewController.notifyDataSetChanged();
    }

    public boolean isVisible() {
        return mIsVisible;
    }

    public boolean isOnResumeAfterOnCreate() {
        return mIsOnResumeAfterOnCreate;
    }

    public boolean isActivityRecreated() {
        return mIsActivityRecreated;
    }



    public TermuxService getTermuxService() {
        return mTermuxService;
    }

    public TerminalView getTerminalView() {
        return mTerminalView;
    }

    public TermuxTerminalViewClient getTermuxTerminalViewClient() {
        return mTermuxTerminalViewClient;
    }

    public TermuxTerminalSessionActivityClient getTermuxTerminalSessionClient() {
        return mTermuxTerminalSessionActivityClient;
    }

    @Nullable
    public TerminalSession getCurrentSession() {
        if (mTerminalView != null)
            return mTerminalView.getCurrentSession();
        else
            return null;
    }

    public TermuxAppSharedPreferences getPreferences() {
        return mPreferences;
    }

    public TermuxAppSharedProperties getProperties() {
        return mProperties;
    }




    public static void updateTermuxActivityStyling(Context context, boolean recreateActivity) {
        // Make sure that terminal styling is always applied.
        Intent stylingIntent = new Intent(TERMUX_ACTIVITY.ACTION_RELOAD_STYLE);
        stylingIntent.putExtra(TERMUX_ACTIVITY.EXTRA_RECREATE_ACTIVITY, recreateActivity);
        context.sendBroadcast(stylingIntent);
    }

    private void registerTermuxActivityBroadcastReceiver() {
        if (mReceiverRegistered) return;
        try {
            IntentFilter intentFilter = new IntentFilter();
            intentFilter.addAction(TERMUX_ACTIVITY.ACTION_NOTIFY_APP_CRASH);
            intentFilter.addAction(TERMUX_ACTIVITY.ACTION_RELOAD_STYLE);
            intentFilter.addAction(TERMUX_ACTIVITY.ACTION_REQUEST_PERMISSIONS);

            registerReceiver(mTermuxActivityBroadcastReceiver, intentFilter);
            mReceiverRegistered = true;
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "registerReceiver failed: " + t);
        }
    }

    private void unregisterTermuxActivityBroadcastReceiver() {
        if (!mReceiverRegistered) return;
        try {
            unregisterReceiver(mTermuxActivityBroadcastReceiver);
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "unregisterReceiver failed: " + t);
        }
        mReceiverRegistered = false;
    }

    private void fixTermuxActivityBroadcastReceiverIntent(Intent intent) {
        if (intent == null) return;

        String extraReloadStyle = intent.getStringExtra(TERMUX_ACTIVITY.EXTRA_RELOAD_STYLE);
        if ("storage".equals(extraReloadStyle)) {
            intent.removeExtra(TERMUX_ACTIVITY.EXTRA_RELOAD_STYLE);
            intent.setAction(TERMUX_ACTIVITY.ACTION_REQUEST_PERMISSIONS);
        }
    }

    class TermuxActivityBroadcastReceiver extends BroadcastReceiver {
        @Override
        public void onReceive(Context context, Intent intent) {
            if (intent == null) return;

            if (mIsVisible && intent.getAction() != null) {
                fixTermuxActivityBroadcastReceiverIntent(intent);

                switch (intent.getAction()) {
                    case TERMUX_ACTIVITY.ACTION_NOTIFY_APP_CRASH:
                        Logger.logDebug(LOG_TAG, "Received intent to notify app crash");
                        TermuxCrashUtils.notifyAppCrashFromCrashLogFile(context, LOG_TAG);
                        return;
                    case TERMUX_ACTIVITY.ACTION_RELOAD_STYLE:
                        Logger.logDebug(LOG_TAG, "Received intent to reload styling");
                        reloadActivityStyling(intent.getBooleanExtra(TERMUX_ACTIVITY.EXTRA_RECREATE_ACTIVITY, true));
                        return;
                    case TERMUX_ACTIVITY.ACTION_REQUEST_PERMISSIONS:
                        Logger.logDebug(LOG_TAG, "Received intent to request storage permissions");
                        requestStoragePermission(false);
                        return;
                    default:
                }
            }
        }
    }

    private void reloadActivityStyling(boolean recreateActivity) {
        if (mProperties != null) {
            reloadProperties();

            if (mExtraKeysView != null && mTermuxTerminalExtraKeys != null) {
                mExtraKeysView.setButtonTextAllCaps(mProperties.shouldExtraKeysTextBeAllCaps());
                mExtraKeysView.reload(mTermuxTerminalExtraKeys.getExtraKeysInfo(), mTerminalToolbarDefaultHeight);
                styleExtraKeysView();
            }

            // Update NightMode.APP_NIGHT_MODE
            TermuxThemeUtils.setAppNightMode(mProperties.getNightMode());
        }

        try {
            setMargins();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setMargins failed: " + t);
        }
        try {
            setTerminalToolbarHeight();
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "setTerminalToolbarHeight failed: " + t);
        }

        try {
            FileReceiverActivity.updateFileReceiverActivityComponentsState(this);
        } catch (Throwable t) {
            Logger.logError(LOG_TAG, "updateFileReceiverActivityComponentsState failed: " + t);
        }

        if (mTermuxTerminalSessionActivityClient != null)
            mTermuxTerminalSessionActivityClient.onReloadActivityStyling();

        if (mTermuxTerminalViewClient != null)
            mTermuxTerminalViewClient.onReloadActivityStyling();

        // To change the activity and drawer theme, activity needs to be recreated.
        // It will destroy the activity, including all stored variables and views, and onCreate()
        // will be called again. Extra keys input text, terminal sessions and transcripts will be preserved.
        if (recreateActivity) {
            Logger.logDebug(LOG_TAG, "Recreating activity");
            TermuxActivity.this.recreate();
        }
    }



    public static void startTermuxActivity(@NonNull final Context context) {
        ActivityUtils.startActivity(context, newInstance(context));
    }

    public static Intent newInstance(@NonNull final Context context) {
        Intent intent = new Intent(context, TermuxActivity.class);
        intent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        return intent;
    }

}
