# 06 — Performance / glitch audit (v2.6.0)

Scope: `TermuxActivity.java` (WebView, overlay, poll, lifecycle, 120 Hz),
`inside.sh` watchdog/tmux/proot, `run.sh` launch path. Read-only audit;
line refs are v2.5.0 tree. User requirement: "must work smooth no glitchs".

## Verdict

The architecture (native black overlay → load only when `web-ready` →
verify DOM → lift) is right and already prevents most error-page flashes.
The remaining glitches are not raw speed; they are **state-machine
hair-triggers** (one failed health check / one mtime change = full-screen
overlay + full SPA reload), a **too-weak "page is OK" test** that lifts
the overlay onto the SPA's own error page (screenshot 2), **desktop-page
WebView settings** (overview zoom + pinch zoom) on a mobile SPA, and
**invisible work** (terminal rendering behind the WebView, 1 Hz main-thread
file I/O forever, 5 s curl under proot forever, wake+wifi locks).
Fix the hair-triggers first; they are what the user sees as "glitch".

---

## Ranked findings

### P0-1. Overlay lifts onto "No OpenCode server found" and then never recovers
`scheduleConnectCheck` (TermuxActivity.java:1849-1904) only rejects the
page if `innerText` contains `Connect to a server`. The SPA's other
failure surface — screenshot 2: **"No OpenCode server found / opencode
serve --service" + "Couldn't load mobile navigation"** — has non-empty
text, so after 2 checks `onWebPageConfirmed()` lifts the overlay,
`mWebPageReady=true`, and the poll loop will never reload again (ready
mtime unchanged, page "ready"). The user is stranded on an error page
with a Retry button that retries against a server the app thinks is fine.
This is the single worst visible glitch and matches the screenshot exactly.
Fix: treat `No OpenCode server found` (and `Couldn't load mobile
navigation`) as a connect-class failure → `onWebConnectPageSeen()` path
(re-pair / wait behind overlay), plus a bounded self-heal: if that text
appears, force one fresh pair publish request (touch a `web-repair-request`
file the watchdog watches) instead of waiting 45 s for a root retry.
Also add a post-confirm watchdog: one cheap DOM probe ~5 s after reveal;
if error text appeared late, re-cover + repair. Never strand.

### P0-2. One transient health failure nukes a working page
`inside.sh:2141` monitor: `while web_health; do sleep 5; done` — a
**single** failed `curl --max-time 2 /api/info` (GC pause, model
streaming saturating the single proot-traced Bun process, thermal
throttle on the S21 FE) exits the loop, deletes `web-ready`+`web-pair-url`,
and Java's poll (1596-1628) responds by re-covering the screen with the
loading overlay and `stopLoading()` — over a page that was working.
Then: `web_service_configure` (whose `service set` **stops the server**),
restart, fresh pair, full SPA reload, lost scroll/draft/SSE state.
Fix hysteresis both sides:
- Watchdog: require **3 consecutive failures over ≥15 s** before
  removing `web-ready`; keep serving the pair file meanwhile.
- Java: when `web-ready` disappears while `mWebPageReady`, grace period
  (e.g. 10 s) before covering; if it reappears with same mtime, do nothing.
- Never `stopLoading()` a confirmed page on a state-file blip.

### P0-3. Every server restart / fresh pair = full reload over a working page
`pollOpenCodeWeb` fresh-pair branch (1648-1660): a new pair mtime loads
the pair URL **even over a working page**, behind the overlay. Pair is
republished on every watchdog restart, and the watchdog restarts on any
P0-2 blip — so blips compound into visible reloads. A reload also drops
SPA state, re-runs the whole JS bundle, re-opens SSE, and replays the
1.6 s connect-check delay (P1-3). Fix: if page is confirmed-ready and
the root URL is unchanged, **don't reload for pair refresh alone**;
redeem the pair code in-page (`fetch('/auth/connect/CODE')` via
`evaluateJavascript`, same thing the SPA does with the hash) or defer
pair reload until the page actually shows connect/no-server. Reload only
on: first load, renderer death, version change (P0-4), or proven-bad page.

### P0-4. Cache: `LOAD_DEFAULT` + service worker can serve a stale SPA against a new server
`setCacheMode(LOAD_DEFAULT)` (1468) respects HTTP cache headers of a
localhost server whose headers we don't control. After an OpenCode
auto-update on launch (`ensure_opencode`, inside.sh:1863+), the binary —
and its embedded SPA — changes, but Chromium's HTTP cache and especially
a **service-worker cache** (WebView persists SW registrations/caches per
origin; `clearCache()` does not clear them) can keep serving the old
`index.html`/assets. Old SPA + new server API = exactly the
"no server / couldn't load navigation" mismatch class. There is
currently **no version signal** in `web-ready` (only URL+ready_at+auth),
so Java cannot detect the skew.
Fix (cache invalidation on version change, keep cache otherwise — it is
what makes reloads fast on localhost):
1. `web_publish_ready` adds `version=<installed_version>` to `web-ready`.
2. Java stores last-seen version in prefs; on change, before load:
   `webView.clearCache(true)` (HTTP cache only — **never**
   `WebStorage.deleteAllData()`/`clearHistory` blindly: localStorage
   holds the pair token), and unregister SW + delete Cache Storage
   in-page once:
   `navigator.serviceWorker?.getRegistrations().then(rs=>rs.forEach(r=>r.unregister())); caches?.keys().then(ks=>ks.forEach(k=>caches.delete(k)))`
   then load root. If no SW exists this is a no-op.
3. Keep `LOAD_DEFAULT` for normal loads (hashed assets are immutable;
   localhost revalidation is ~free). Do **not** switch to `LOAD_NO_CACHE`
   permanently — that re-downloads/re-parses the bundle on every reload
   and makes P0-3 reloads visibly slower.
4. Defer auto-update until after `web-ready` is published and the page
   is confirmed (or to next launch): updating the binary under a running
   managed service creates old-server/new-binary skew mid-session, and
   the 260 MB download+extract competes with first paint.

### P1-1. Desktop zoom settings on a mobile SPA (`useWideViewPort` + `loadWithOverviewMode` + pinch zoom)
1468-1476: `setSupportZoom(true)`, `setBuiltInZoomControls(true)`,
`setUseWideViewPort(true)`, `setLoadWithOverviewMode(true)`,
`setTextZoom(100)`. For an SPA that ships
`<meta name=viewport content="width=device-width, initial-scale=1">`:
- `useWideViewPort(true)` is correct (respect the meta).
- `loadWithOverviewMode(true)` is for desktop pages: it zooms out to fit
  content width. If any element overflows (wide code block, `100vw`
  plus scrollbar, skeleton bar), initial scale is computed < 1 and the
  whole SPA renders shrunk/cropped — consistent with screenshot 2's
  odd proportions (oversized card, skeleton bar floating top-left) —
  and the scale can stick across keyboard/rotation resizes.
- Pinch/double-tap zoom lets an accidental gesture leave the app
  zoomed with no obvious reset; focus-zoom on small-font inputs shifts
  layout. An app-shell SPA should not zoom at the OS level.
Recommended exact settings for this localhost mobile SPA:
```java
settings.setUseWideViewPort(true);        // respect viewport meta
settings.setLoadWithOverviewMode(false);  // no overview shrink
settings.setSupportZoom(false);           // app shell, not a document
settings.setBuiltInZoomControls(false);
settings.setDisplayZoomControls(false);
settings.setTextZoom(100);                // ignore system font-scale breakage
settings.setInitialScale(0);              // default; meta decides
settings.setLayoutAlgorithm(WebSettings.LayoutAlgorithm.NORMAL);
settings.setMinimumFontSize(8);           // defaults; don't inflate
settings.setMinimumLogicalFontSize(8);
webView.setInitialScale(0);
```
(Accessibility tradeoff of disabling zoom is real; if kept for a11y,
keep `supportZoom` but still drop overview mode and reset scale on
reveal — `webView.zoomOut()` loop is not reliable, prefer disabling.)

### P1-2. Loading overlay text is clipped (screenshot 1: "Pairi / Conne")
`setupOpenCodeWebOverlay` (1534-1562): `loadingBox` is `WRAP_CONTENT`
centered in a `FrameLayout`; the sub-text is one long unwrapped line.
When the box measures wider than the screen (long sub-text, large
system font scale — `setTextSize` is in sp, so font scale applies),
`Gravity.CENTER` centers the oversized box and both sides clip; the
title appears to start at screen center and truncate. Also the overlay
lives inside `activity_termux_root_relative_layout`, which carries
`layout_marginHorizontal=3dp` plus user terminal margins
(`setMargins`, 870-878) — the "full-screen" web UI is inset by terminal
margins, and `fitsSystemWindows=true` + translucent status/nav bars
(theme) double-count insets.
Fix: overlay as a direct child of the root with zero margins in web
mode; loading column `MATCH_PARENT` width with 32 dp horizontal padding,
`maxWidth` ~420 dp, texts `gravity=center`, `maxLines=2`,
`ellipsize=end`; ignore font scale for the loading texts or cap it.
Zero the terminal margins while `mWebMode` (restore for installer).

### P1-3. Artificial 1.6 s reveal delay + expensive `innerText` probes
Every load: `onPageFinished` → check at +700 ms → if "ok" and attempt<1,
**another** check at +900 ms → reveal. Minimum 1.6 s of loading screen
after the page already finished, on every cold start, reload, and
renderer recreation — perceived as lag/glitch. Each probe reads
`document.body.innerText`, which forces a full layout/reflow of the SPA
DOM (and up to 9 probes over ~8 s if empty). Fix: probe at +150 ms,
confirm on first "ok" that also passes the error-text denylist (P0-1),
and make the probe cheap: `document.body.textContent.slice(0,4000)`
(no layout) + presence of an app-root child
(`document.querySelector('#root,#app,[data-...]')?.childElementCount`).
Better still: inject a one-shot `MutationObserver` that resolves when
app content mounts or error text appears — zero polling, reveal on
actual paint readiness. Keep a hard timeout (~6 s) → reveal anyway
(current attempt-8 fallback is good; keep it).

### P1-4. Reveal is an instant cut onto a still-settling SPA
`onWebPageConfirmed` sets overlay `GONE` in one frame. The SPA may
still be swapping skeleton→content, loading fonts, or resizing for the
keyboard/insets — user sees layout shift right after the cut
(screenshot 2's skeleton bar is this moment, frozen). Fix smooth reveal:
wait for two stable frames after confirm (`requestAnimationFrame` ×2
via evaluateJavascript, or `WebView.postVisualStateCallback` API 23+ —
the correct primitive: fires when the frame is actually drawn), then
fade overlay alpha 1→0 over ~180 ms and set `GONE`. Keep overlay and
page background the **same** color (currently both `0xFF0C0C0C` — good;
window background is `@color/black`, close enough, but unify all three
to one value so no step is visible). Do not fade if reveal follows an
error repair — cut is fine there.

### P1-5. Terminal keeps rendering behind the WebView (overdraw + CPU)
`showWebOverlay` (1740-1757) hides only the extra-keys toolbar. The
`TerminalView`, drawer layout, and session keep drawing/invalidating
(cursor blink, tmux status-interval 15 redraws, watchdog `ui_row`
output, `pipe-pane` history) under a full-screen opaque WebView, which
itself sits under the loading overlay: 3 full-screen layers, and the
terminal layer is pure waste in web mode. Fix: in web mode set
drawer/terminal `INVISIBLE` (not `GONE` — avoids relayout of the
installer surface and keeps session geometry) and pause cursor blink;
restore on `hideWebOverlay`. Also `setWillNotDraw` on the overlay
container's non-drawing parents where safe.

### P1-6. 1 Hz poll forever, on the main thread, with file I/O
`mWebPollRunnable` reposts every 1000 ms for the life of the activity
(301-306), each tick: stat `installed`, read `web-ready` + `web-url`,
stat ready/password/pair, read `web-pair-url`, `SharedPreferences`
lookup — all on the UI thread, even when the page has been confirmed
for an hour. Individually sub-ms on flash, but it wakes the CPU 60×/min,
competes with scroll/animation frames, and `showWebLoading` calls
`setText` every tick while waiting (layout invalidation 1×/s even when
text is unchanged). Fix: state-dependent cadence — 250 ms while
waiting for first ready (faster reveal than today's up-to-1 s poll
latency), 1 s while loading/pairing, **5–10 s once confirmed** (only
watching for restart/version change); or `FileObserver` on the state
dir with poll as fallback. Cache `pairedPairMtime` in a field;
`setText` only when changed; do the reads on a background thread and
post results. Also remove connect-check/retry callbacks in
`onPause`/`onDestroy` (currently only poll+retry are removed; a pending
connect check can `evaluateJavascript` on a paused/destroyed view —
guarded, but it still wakes and races the next resume).

### P1-7. Lifecycle: pause/resume and restore cause reload flashes
- `onPause` → `mWebView.onPause()` pauses JS timers/rendering; the SSE
  socket stays open, the server buffers, and on resume the SPA gets a
  burst + likely reconnect/refetch storm — visible as a content jump.
  Poll also stops in pause, so a server death in background is only
  discovered on resume, then P0-2/P0-3 fire in the user's face.
  Mitigation: on resume, if page was confirmed and ready-mtime/version
  unchanged, **do nothing** (no reload, no overlay) and let SSE
  reconnect in-page; only cover if the post-resume DOM probe finds
  error text. Consider not calling `webView.onPause()` for short
  pauses (it is global to all WebViews and stops timers the SPA may
  need for keepalive); `pauseTimers` tradeoffs should be deliberate.
- Renderer priority `IMPORTANT, waivedWhenNotVisible=true` (1490):
  correct for memory, but a background renderer kill → recreate →
  full reload + 1.6 s check on return. Acceptable if P0-3/P1-3 fixes
  land (fast, no pair reload); keep as is.
- `saveState`/`restoreState` (641-650, 1564-1588): restored page is
  marked `mWebPageReady=true` **without** the DOM check — a restored
  connect/no-server page is shown immediately. Run the same confirm
  probe after restore before lifting the overlay. Note `saveState`
  does not preserve JS heap/scroll reliably; treat restore as a fresh
  load for UX purposes.
- `configChanges` (manifest) lacks `uiMode|fontScale`: toggling system
  dark mode or font size recreates the activity → WebView reload flash.
  Add `uiMode|fontScale|locale|layoutDirection` (SPA handles its own
  theme; we just must not recreate).
- Back (1285-1295): `canGoBack()` history includes `#pair=` and
  connect entries; going back lands on them with `mWebPageReady=true`
  and `onPageFinished` early-returns, so no re-check — user can back
  into the connect page and strand. Fix: prune history after confirm
  (`clearHistory()` once confirmed — safe, SPA is single-page) or
  re-run the error-text probe on any back navigation. Predictive-back
  (API 34+) is not handled; `onBackPressed` still works but without
  the gesture preview — register an `OnBackPressedCallback`.

### P1-8. Keyboard / insets: three systems fighting
`showWebOverlay` sets `SOFT_INPUT_ADJUST_RESIZE` (never restored),
root view has `fitsSystemWindows=true`, theme has translucent
status+nav bars, `TermuxActivityRootView.onGlobalLayout` adjusts a
bottom margin for the terminal (active if the margin-adjustment pref
is on), and there's a 1 dp bottom-space view. In web mode these stack:
viewport height can shrink twice (resize + margin), `100vh`/`dvh` in
the SPA jumps, and the composer can sit under the nav bar or float.
Fix for web mode: `WindowCompat.setDecorFitsSystemWindows(window,false)`,
apply system-bar + IME insets as padding **once** on the overlay via
`ViewCompat.setOnApplyWindowInsetsListener`, disable the terminal
margin listener while `mWebMode`, keep `ADJUST_RESIZE`. Verify with
gesture nav and 3-button nav; screenshot 2 shows content ending above
a large black void — consistent with inset double-counting.

### P2-1. 120 Hz forcing: keep, but move and soften
`onCreate` (382-402) sets `preferredDisplayModeId` +
`preferredRefreshRate` **after** `setContentView`, same-resolution
guarded (good). A mode switch itself can flash/resize once at startup;
forcing 120 Hz while the loading spinner or an idle SPA is up costs
battery/heat on the S21 FE and Chromium may still cap WebView at
60 Hz for content. Fix: set window attributes before `setContentView`
(or in theme), prefer `preferredRefreshRate` only (let the system pick
the mode), and on API 31+ use `Surface.setFrameRate` /
`Window.setFrameRateCategory` semantics if available. Don't churn the
mode on resume/pause.

### P2-2. Scrollbars / overscroll / layer / hardware acceleration
Not set today, defaults apply: vertical scrollbar enabled with
`SCROLLBARS_INSIDE_OVERLAY` (1461) — a native scrollbar can paint over
the SPA's own scroll containers; overscroll glow stretches the page
edge (reveals background mismatch). Recommend:
```java
webView.setVerticalScrollBarEnabled(false);
webView.setHorizontalScrollBarEnabled(false);
webView.setOverScrollMode(View.OVER_SCROLL_NEVER);
webView.setScrollbarFadingEnabled(true); // moot if disabled
```
Hardware acceleration: manifest doesn't disable it → on by default
(API 14+); correct, leave it. Do **not** set a layer type
(`LAYER_TYPE_HARDWARE/SOFTWARE`) on the WebView — it has its own
surface; a layer adds a full-screen offscreen buffer, blur on zoom,
and memory. `setOffscreenPreRaster(true)` (API 23+) can smooth the
first reveal/scroll at some memory cost — optional, test on device.
`forceDark`/algorithmic darkening: leave off; SPA is already dark and
forced darkening inverts images/code themes. Mixed content
`COMPATIBILITY_MODE` (1480) and safe-browsing off are fine for
localhost. `setMediaPlaybackRequiresUserGesture(false)`,
`javaScriptCanOpenWindowsAutomatically(true)` with
`supportMultipleWindows(false)` are harmless here.

### P2-3. Watchdog + proot steady-state load
- `web_health` curl every 5 s forever (2141), including screen-off,
  under proot (ptrace on every syscall of bash/curl/Bun/tmux), with
  partial wake lock + `WIFI_MODE_FULL` wifi lock held by
  `TermuxService`. 12 wakeups/min minimum, each a fork+exec+HTTP
  round-trip through the traced server. Fix: 15 s interval once
  healthy (with P0-2's 3-failure rule that's still ≤45 s detection;
  Java's error-text probe covers user-visible failure faster), back
  off to 30 s when the app is backgrounded (state file from Java),
  and use a cheaper probe (bash `/dev/tcp` + minimal HTTP, or
  `curl --max-time 1` — but keep auth correctness; an unauthenticated
  401 still proves liveness if that's acceptable to the security
  audit). The wake/wifi locks are a product decision (server must
  survive), but they make every periodic job a battery line item.
- tmux: `history-limit 100000` (pane scrollback RAM), `pipe-pane`
  appending all output to `session-history.log` forever (rotation is
  copy-truncate; the cat process + file writes run under proot),
  `status-interval 15` redraws, and a full `tmux attach` client
  rendering into the invisible terminal (P1-5). In web mode the pane
  only runs the watchdog: reduce history-limit for the web session,
  drop `pipe-pane` for the web pane (or cap/rotate aggressively),
  `status off` for the web session. Keep TUI session settings for
  `cli` mode.
- proot overhead is architectural (every guest syscall traced; Bun
  file-watching/git/ripgrep pay it). Can't remove without leaving
  Debian; mitigate by keeping hot paths out of the guest where
  possible (health probe from host side against 127.0.0.1:4096 would
  avoid guest curl entirely — host curl exists in Termux; the port is
  shared via localhost) and by not spawning guest processes on timers.

### P2-4. Launch-path latency (cold start to reveal)
Serial chain before first paint, even when the server is already
running: Java poll latency (≤1 s) → `run.sh`: `auto_repair_fast`
(find/grep sweeps, `dpkg --audit` via `repair_dpkg` in
`ensure_termux_packages` every launch) → `ensure_debian` stat →
proot login → `inside.sh`: `ensure_tools` (`command -v` × ~20 across
core/pack/topup), `ensure_opencode` (version cache + latest cache +
bin-ok cache — well cached, good; but a **missing** latest-cache makes
`latest_version` a synchronous curl up to 12 s before the server
starts, inside.sh:1646) → tmux session surgery (~15 tmux client
forks: has-session/list-panes/set-option ×5/set-environment ×12,
all under proot) → `web_health` → possibly `service get` ×3 +
`pair` (each a cold Bun spawn of a ~260 MB binary under proot) →
publish pair+ready → Java poll → load → pageFinished → +1.6 s checks.
Fixes, in order: (1) P1-3/P1-6 (reveal delay + poll cadence) — pure
win, no backend change; (2) if `web-ready` already exists and health
is good, Java should load immediately on activity create without
waiting for scripts to re-run the whole chain — scripts still run for
repair, but must not gate an already-healthy page, and their CPU
(proot/Bun spawns) shouldn't compete with first paint: consider
deferring `ensure_opencode` update check and tmux env churn until
after reveal; (3) never synchronous network on launch path — missing
latest-cache should behave like stale cache (answer empty, refresh in
background); (4) collapse tmux set-option/set-environment into one
`tmux source-file`/chained command; (5) skip `dpkg --audit` when
installed marker + last-clean stamp are fresh.

### P2-5. SSE reconnect storms
Each reload (P0-3), resume (P1-7), and renderer recreation drops and
reopens the SPA's SSE/event stream; the server then replays state and
the SPA refetches — under proot, on the same CPU as the UI. Reducing
reloads (P0-2/P0-3) is the fix; additionally, don't `stopLoading()`
on state-file blips (it kills in-flight SSE), and after a genuine
restart, the pair-in-page redemption (P0-3) avoids a second reconnect.

---

## Recommended WebView config (complete, localhost mobile SPA)

```java
webView.setBackgroundColor(0xFF000000); // == overlay == windowBackground
webView.setFocusable(true);
webView.setFocusableInTouchMode(true);
webView.setVerticalScrollBarEnabled(false);
webView.setHorizontalScrollBarEnabled(false);
webView.setOverScrollMode(View.OVER_SCROLL_NEVER);
// no setLayerType — WebView owns its surface
WebSettings s = webView.getSettings();
s.setJavaScriptEnabled(true);
s.setDomStorageEnabled(true);            // pair token lives here — keep
s.setDatabaseEnabled(true);
s.setCacheMode(WebSettings.LOAD_DEFAULT); // + version-change invalidation (P0-4)
s.setUseWideViewPort(true);
s.setLoadWithOverviewMode(false);
s.setSupportZoom(false);
s.setBuiltInZoomControls(false);
s.setDisplayZoomControls(false);
s.setTextZoom(100);
s.setLayoutAlgorithm(WebSettings.LayoutAlgorithm.NORMAL);
s.setLoadsImagesAutomatically(true);
s.setMediaPlaybackRequiresUserGesture(false);
s.setSupportMultipleWindows(false);
s.setJavaScriptCanOpenWindowsAutomatically(true);
s.setMixedContentMode(WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE);
s.setAllowFileAccess(false);
s.setAllowContentAccess(false);
s.setGeolocationEnabled(false);
s.setSafeBrowsingEnabled(false);          // API 26+, localhost only
webView.setRendererPriorityPolicy(
    WebView.RENDERER_PRIORITY_IMPORTANT, true); // API 26+
// CookieManager accept + third-party: keep as is.
```

## Smooth-reveal protocol (summary)

1. Overlay up (pure black, same as page/window bg), page loads behind it.
2. Confirm = cheap textContent probe / MutationObserver: app content
   present **and** no `Connect to a server` / `No OpenCode server found`
   / `Couldn't load mobile navigation`; timeout 6 s → reveal anyway.
3. `postVisualStateCallback` → fade overlay 180 ms → `GONE`;
   `clearHistory()`; poll drops to 5–10 s.
4. Blips (ready file gone <10 s, one health fail, resume with same
   version) never re-cover a confirmed page.
5. Version change in `web-ready` → clear HTTP cache + unregister SW →
   one reload behind overlay. Pair refresh alone → redeem in-page.

## Verify on device (S21 FE)

- Cold start, warm start, return-from-background, dark-mode toggle,
  keyboard open/close, rotation: no white/black step, no zoom change,
  no overlay re-cover; time-to-reveal logged at each stage.
- Kill the server mid-session; confirm ≤1 overlay episode and
  auto-recovery without touching Retry.
- Simulate one health failure (SIGSTOP server 3 s): page must not blink.
- Update OpenCode; confirm new SPA loads (no stale-SW mismatch).
- `dumpsys gfxinfo` frame stats + battery historian for poll/watchdog
  wakeups before/after cadence changes.
