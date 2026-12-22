# 02 — WebView state machine audit (v2.5.0 → v2.6.0)

Scope: `TermuxActivity.java` fields ~251–330, overlay/poll/pair/DOM-check/WebViewClient
~1321–2100, `onResume/onPause/onDestroy/onSaveInstanceState/onBackPressed`, plus the
state-file contract in `assets/opencode/inside.sh` (`web_serve_watchdog` ~2100–2160).
Read-only audit; exact changes for the integrator are in §5–§8.

## 1. Root cause of the screenshot (proven from code)

The revealed page ("No OpenCode server found / Start OpenCode Desktop, or run:
`opencode serve --service` / Retry" + toast "Couldn't load mobile navigation") passed
verification by design. `scheduleConnectCheck()` (~1848–1905) is a **negative check with
one string**:

```js
if (t.indexOf('Connect to a server') >= 0) return 'connect';
return t.trim().length > 0 ? 'ok' : 'empty';
```

Any non-empty `innerText` that is not literally "Connect to a server" is `ok` — including
the no-server page, a skeleton/loading placeholder, an HTTP error body, a toast, or the
mobile-nav error. Worse, the timing guarantees a false confirm on a slow-failing SPA:

- Checks run at +700 ms and +900 ms after `onPageFinished` (attempt 0 → 1). Two `ok`
  samples ⇒ `onWebPageConfirmed()` lifts the overlay (~1885). The SPA typically paints a
  shell/skeleton first (non-empty text ⇒ `ok`), then its API fetch fails and it paints
  "No OpenCode server found" seconds later — **after** confirmation.
- Once `mWebPageReady=true`, nothing ever looks again: `scheduleConnectCheck` returns
  early if `mWebPageReady`, `onPageFinished` returns early ("in-app navigation"),
  `onPageStarted` ignores loads, and `pollOpenCodeWeb()` only acts on a fresh pair file,
  a `web-ready` mtime change, or the awaiting-pair state. Post-reveal degradation
  (server dies, token expires, SPA drops to connect/no-server) is **undetectable** in
  v2.5.0. This alone explains "it says this error always": once revealed, it stays.
- The watchdog cannot rescue it either: `web_health()` probes `/api/info` with basic
  auth. If the server is healthy but the SPA is unpaired/token-rejected, health passes
  forever, no fresh pair is ever published, and Java has no way to ask for one (see §3.7).

Two more independent reveal paths bypass DOM verification entirely:

- **restoreState** (`setupOpenCodeWebOverlay` ~1564–1588): if `web-ready` exists and the
  restored URL is local, non-pair, and no pair is pending, it sets `mWebPageReady=true`
  blind. A restored no-server/connect page is revealed by `showWebOverlay()` with zero
  checks. `saveState()` also happily saves the error page (saved unconditionally in
  `onSaveInstanceState` ~645), so rotation/process-death can resurrect it.
- **Empty-page timeout** (~1887–1900): after 8 empty checks (~7.9 s) or an
  `evaluateJavascript` exception, it calls `onWebPageConfirmed()` anyway ("do not trap
  the user"). A blank/skeleton/error page that never paints text is revealed.

## 2. Loading-text clipping ("Pairi / Conne")

`setupOpenCodeWebOverlay` ~1533–1563: `loadingBox` is `WRAP_CONTENT × WRAP_CONTENT`
centered in the overlay; both `TextView`s are added with **no LayoutParams** (default
wrap), no horizontal padding, no `maxWidth`, no `maxLines`/ellipsize. The long subtext
("Connecting this app to your local OpenCode server") forces the box wider than the
screen at large font/display scale; a centered over-wide box overflows **both** sides,
so title and subtext clip symmetrically — exactly the screenshot. Contributing factors:
the overlay is added inside `activity_termux_root_relative_layout`, which has
`layout_marginHorizontal=3dp` and sits under `fitsSystemWindows=true`, so the "full
screen" overlay is not edge-to-edge; `showWebLoading()` is re-invoked every poll tick
(1 s) in awaiting/starting states and calls `setText()` unconditionally, which will
restart any text animation the new UI adds. Fix in §7.

## 3. Every flaw found

### 3.1 DOM verification
1. One bad string only; no no-server/mobile-nav/failed-connect markers (see §1).
2. No **positive** app markers: "any text" is treated as "the real app".
3. Only 2 samples, ~1.6 s total, then permanent trust. SPA paint-after-finish and
   fetch-fail-late both slip through.
4. `innerText` of the whole body: includes toasts/banners, misses shadow-DOM/iframe
   text, forces full layout on every probe (expensive once a long chat is rendered —
   relevant for the continuous monitor in §5; probe must cap work, §6).
5. Result parsing via `value.contains("ok")` on the JSON-quoted string is fragile;
   return a structured token and compare exactly after unquoting.
6. Non-local current URL in the check ⇒ silent `return`: `mWebLoadInFlight` stays true
   forever, poll never reloads (it requires `!mWebLoadInFlight`), no retry scheduled.
   Same dead-end on SSL error (`handler.cancel()` with no state change) and on a
   document load that never finishes (no load timeout anywhere).
7. `isConnectEndpointUrl` branch: 5 checks × 900 ms then connect-seen — but a redirect
   chain that lands on root with the connect form painted is only caught by the one
   string; `/auth/connect` returning an error body with other text is `ok`.

### 3.2 Overlay lift conditions
`onWebPageConfirmed()` is reachable from: 2× `ok`, empty-timeout, JS exception. It also
**poisons pairing**: `markPaired(mWebPairAttemptedMtime)` records the pair as confirmed
on a false `ok`, so that pair file is never retried (`freshPair` requires
`pairMtime != pairedPairMtime()`), even though the token was never stored. Overlay lift
is instant `GONE` (no fade, visible pop + possible white/0x0C flash mismatch), and
`showWebOverlay()` lifts it whenever `mWebPageReady` is stale-true (restore, re-show
after installed-file flip) without re-verification. The loading overlay is not
`clickable`/`focusable`: `FrameLayout` + `TextView` children don't consume touches, so
taps **fall through to the hidden WebView** — the user can blindly tap "Retry"/connect
controls behind the loading screen.

### 3.3 Pair mtime logic
1. Identity = mtime only. `atomic_write` (mktemp+rename) can republish a **new code with
   the same mtime** (same millisecond / coarse filesystem timestamp granularity), and
   Java then treats it as already-attempted/already-paired and ignores it forever.
2. `mWebPairAttemptedMtime` is in-memory only: process death re-loads the same
   (possibly consumed/expired one-time) code, lands on connect/no-server, then waits.
3. Conversely `pairedPairMtime` (SharedPrefs) survives things that invalidate the token:
   server password change, service data reset, WebView storage eviction. Nothing
   re-validates it; only a *newer* pair file or a connect-page detection recovers —
   and the no-server page is not detected (§1).
4. `freshPair` pre-empts even a healthy revealed page on every launch (by design, to
   refresh the token) — acceptable, but combined with §3.2 a failed re-pair can replace
   a working page with a revealed error page. It is also checked before
   `mWebAwaitingPair`/restart handling and is not gated on an in-flight load.
5. **Fragment-only navigation**: if the WebView is already at `http://127.0.0.1:4096/`,
   `loadUrl("http://127.0.0.1:4096/#pair=CODE")` may be treated as a same-document
   fragment change; if the SPA only reads `#pair=` at boot, redemption never happens and
   no `onPageFinished` fires — the check that does run sees the old page. Same for
   root-retry after a pair URL (fragment removal). This is a plausible contributor to
   "pairing never completes" on relaunch. Pair loads must force a real document load
   (§5.4).
6. Pair URL stays in WebView history: Back can return to `#pair=CODE`/connect page
   while `mWebPageReady=true`, so it is shown unchecked; re-redeeming a consumed code
   can also break a working session.
7. Origin pinning: `isLocalWebUrl` accepts `127.0.0.1`, `localhost`, `::1`, any port,
   http or https. `localhost` and `127.0.0.1` are **different origins** — a token stored
   under one is invisible to the other. Scripts publish `127.0.0.1:4096`; Java should
   pin exactly that origin for loads, auth, and verification.

### 3.4 Awaiting-pair dead-end
`onWebConnectPageSeen()` → `mWebAwaitingPair=true`. Poll then only waits for a newer
pair file; scripts publish one only on launch/restart/health-failure, and health
(`/api/info` + basic auth) passes while unpaired — so the wait is unbounded. The single
45 s root retry sets `mWebAwaitingPair=false` and loads root; if that lands on connect
again, `onWebConnectPageSeen` re-arms awaiting with a fresh timestamp and
`mWebAwaitingRootRetryDone=false`, so it loops every ~45 s **forever**, silently, with
no escalation and no request to the scripts. If it lands on no-server, §1 reveals it.
The password-changed pair-retry branch in poll is unreachable while awaiting (awaiting
returns first). Wall-clock `System.currentTimeMillis()` is used for the 45 s deadline
(clock changes break it; use `elapsedRealtime`).

### 3.5 Main-frame errors / retry
1. `onReceivedError`: every main-frame error, including `ERR_ABORTED (-3)` caused by
   our own `stopLoading()`/superseding `loadUrl`, triggers `onWebMainFrameFailure()` →
   `stopLoading()` + retry. It can kill a healthy navigation and self-perpetuate.
   No error-code or URL discrimination.
2. `onReceivedHttpError`: only ≥500. 401/403/404 main-frame bodies (auth page, error
   JSON rendered as text) sail into the DOM check and count as `ok`.
3. Subresource/API/SSE failures are ignored entirely — yet that is precisely the
   no-server failure mode (document 200, API fetch fails, SPA paints the error card).
   DOM monitoring (§5) is the fix, not subresource callbacks.
4. Retry (`mWebRetryRunnable`): reloads `mWebLoadedUrl` — which may be a stale
   one-time pair URL — whenever `web-ready` merely exists, backoff capped at 4 s,
   **infinite**. It races poll's fresh-pair load (two loads, generation churn) and
   fires after `stopLoading()` in the ready-file-gone branch, reloading a stale URL
   the moment `web-ready` reappears, possibly before the new pair file is read.
5. `stopLoading()` does not stop already-running SPA JS/SSE/timers; the covered page
   keeps mutating behind the overlay and can be in any state when later revealed
   without re-verification (e.g. ready-file flap: cover → stop → ready returns →
   `serverRestarted` reloads, OK; but auth-cancel and awaiting paths reveal via
   root-retry/confirm without a fresh full verify).
6. `mWebPairInFlight` is not cleared on main-frame failure or auth cancel, so stage
   text/state can stick on "Pairing…" and later logic misreads it.

### 3.6 HTTP auth
1. `onReceivedHttpAuthRequest` proceeds with the OpenCode password for **any host/realm**
   that challenges — including a subresource on an external origin. Credential leak;
   must pin host `127.0.0.1` + port 4096.
2. Attempt counter is global (not per load/host), reset only on confirm/fresh-pair/
   restart. After 3 attempts: `handler.cancel()`, `mWebLoadInFlight=false`,
   `mWebAuthWaitPasswordMtime` set — but poll's final branch
   (`!mWebPageReady && !mWebLoadInFlight` → `loadWebUrl(url)`) reloads root on the next
   1 s tick, auth challenges again, attempts already ≥3, cancel again… a ~1 s
   infinite reload/401 loop with overlay text flicker. The "wait for password change"
   intent is defeated by that branch.
3. The pre-emptive `Authorization` header in `loadWebUrl` applies only to the first
   document request — the comment claiming subresources/SSE authenticate is wrong;
   they rely on the auth handler / cookies / token. (Keep the header; fix the comment
   and don't depend on it.)

### 3.7 No Java→scripts repair channel (the structural gap)
Java can only *observe* state files. Every recovery that needs a fresh pair code or a
service restart depends on the watchdog independently deciding to act, which it won't
while `/api/info` is healthy. Hence: connect page ⇒ wait forever; no-server page ⇒
revealed. §5.5 defines the missing `web-repair-request`/`web-repair-ack` contract.
(Java *can* write files in `$HOME/.opencode-apk` — same UID as Termux home; it just
cannot run shell in Debian.)

### 3.8 Poll / lifecycle races
1. Poll runnable reposts itself unconditionally at the end of `run()`; if `onPause`
   removes callbacks while a poll is executing, the poll re-arms and keeps running in
   the background. `onStop` doesn't remove web callbacks at all. Connect-check
   runnables are never removed on pause/destroy: they can fire while paused (confirm +
   lift overlay in background) or after `onDestroy` (`view.getUrl()` on a destroyed
   WebView, outside the try/catch).
2. Poll reads pair/ready/password as three separate files with no consistency: new pair
   + old ready, ready deleted mid-read, mtime equality across a restart that rewrites
   within the same timestamp tick (`serverRestarted` missed ⇒ stale page trusted).
   `web-ready` content already carries `ready_at=<sec>`; identity should be content,
   not mtime (§5.4).
3. File I/O + `pairedPairMtime()` SharedPrefs read on the main thread every 1 s —
   small, but cache identities and only re-read on mtime/size change.
4. `onResume`: restarts poll but never re-verifies a revealed page. Server can die
   while backgrounded (watchdog killed, `web-ready` stale because nobody removed it)
   and the user returns to a no-server SPA. No Java-side health probe exists.
5. `onPause`: `mWebView.onPause()` + cookie flush — good; but localStorage (the pair
   token) has no flush API and Chromium persists it asynchronously, so a kill shortly
   after pairing can lose the token while `pairedPairMtime` says paired (§3.3.3).
   Mitigation is detection + repair, not flushing.
6. `onDestroy`: doesn't bump `mWebCheckGeneration`, doesn't cancel pending
   connect-check/retry runnables (retry is removed; checks aren't), doesn't flush
   cookies. `mWebHandler` callbacks retain the activity.
7. Back: `canGoBack()` includes pair/connect/error history entries (§3.3.6); when not
   page-ready it minimizes even mid-repair (fine) but there is no way to reach a native
   retry UI because none exists.

### 3.9 Renderer death
`onRenderProcessGone` recreates the WebView at the same overlay index (correct: under
the loading overlay) but: doesn't clear `mWebAwaitingPair`/`mWebMainFrameError`/auth
attempts; forces `mWebReadyMtime=0` so poll takes the restart branch and loads **root**
even if pairing was unconfirmed (fresh-pair check compares against the already-attempted
mtime, so the pair is not retried); doesn't `requestFocus()`/`onResume()` the new view;
doesn't flush cookies before `destroy()`; if `createOpenCodeWebView()` throws, the catch
swallows it and `mWebView` still points at the dead view while returning `true` — poll
then drives a corpse. No crash-loop bound: repeated renderer deaths recreate forever.
Note minSdk 21: `onRenderProcessGone` is API 26+ (framework simply won't call it below;
pre-26 renderer death kills the app — acceptable, but don't add API-26-only calls
outside the callback without guards; existing `RENDERER_PRIORITY_IMPORTANT` is guarded).

### 3.10 WebView settings / glitches
- `setSupportZoom(true)+setBuiltInZoomControls(true)` (controls hidden): double-tap/
  pinch zoom fights the SPA's own gestures; `setUseWideViewPort(true)+
  setLoadWithOverviewMode(true)` can initial-zoom-out then snap — a visible glitch on
  reveal. For an app-like SPA with its own viewport meta: overview mode off, keep
  wide viewport, consider zoom off (trade-off: no pinch-zoom of code; recommend zoom
  **off** for app feel, textZoom stays 100).
- `MIXED_CONTENT_COMPATIBILITY_MODE` + third-party cookies + `JavaScriptCanOpenWindows
  Automatically` + media autoplay: broader than a localhost app needs. Page is http, so
  mixed-content mode mainly permits insecure subresources from any https frame the SPA
  embeds. Recommend `MIXED_CONTENT_NEVER_ALLOW` (verify SPA assets are all same-origin
  http; if an https embed breaks, revisit), third-party cookies off.
- `LOAD_DEFAULT` cache: after a server upgrade the cached SPA shell can mismatch the
  API and paint no-server/mobile-nav errors. Pair/root loads should bypass cache for
  the document (cache-busting query, §5.4) or `LOAD_NO_CACHE` for the boot load, then
  back to default. (Don't `clearCache` routinely — slow, and doesn't fix origin data.)
- No `onProgressChanged`, no `onConsoleMessage`, no `doUpdateVisitedHistory`: zero
  visibility into SPA errors; add console logging (level + capped message, never
  tokens) — it would have shown the mobile-nav fetch failure in logcat.
- `shouldOverrideUrlLoading` doesn't check `isForMainFrame()`: subframe navigations to
  external URLs also spawn external intents; any scheme (`intent:`, `file:`) is handed
  to `ACTION_VIEW`. Restrict: main-frame only, http/https external only.
- Download listener accepts any URL/scheme similarly; restrict to http/https.
- Keyboard: `SOFT_INPUT_ADJUST_RESIZE` is set in `showWebOverlay()` and never restored
  in `hideWebOverlay()`; manifest has no `windowSoftInputMode`, and `configChanges`
  lacks `uiMode|fontScale` (theme/font change recreates activity ⇒ restoreState path,
  §1). Resize is right for web inputs; restore terminal mode on hide, and expect SPA
  relayout on keyboard open (visualViewport) — no Java fix beyond not also panning.
- Scrollbars inside overlay + default overscroll glow over a black app = visible
  non-native glitches: `setOverScrollMode(OVER_SCROLL_NEVER)`, scrollbars off
  (`setVerticalScrollBarEnabled(false)` etc.) — SPA scrolls its own panes.
- Background `0xFF0C0C0C` everywhere vs the pure-black theme the user asked for; unify
  to the new theme color so reveal has no shade step.

## 4. Design principles for v2.6.0

1. **Overlay visibility is derived from state, never toggled ad hoc.** Visible in every
   state except `REVEALED`. Cover instantly (alpha 1, no animation); reveal with a
   200–250 ms fade only.
2. **Reveal requires positive proof**, not absence of one bad string: no bad markers
   **and** strong app markers, on consecutive probes. Unknown ⇒ keep verifying, then
   repair — never reveal on timeout.
3. **Monitoring never stops.** Revealed is a monitored state; degradation re-covers and
   auto-repairs. This is what makes a permissive weak-good fallback safe.
4. **Every wait is bounded and escalates** to the scripts via the repair-request file;
   the terminal state is a **native** error card with Retry — never the SPA error page,
   never an infinite spinner.
5. **Identities are content hashes**, not mtimes. Deadlines use `elapsedRealtime`.
   One state-transition method; all timers owned by it.

## 5. Bulletproof state machine (exact)

### 5.1 States
Replace the boolean soup (`mWebPageReady/mWebLoadInFlight/mWebPairInFlight/
mWebAwaitingPair/mWebMainFrameError`) with:

```java
enum WebState { INSTALLER, STARTING, PAIRING, LOADING, VERIFYING,
                REVEALED, DEGRADED, AWAITING_REPAIR, NATIVE_ERROR }
```
Keep the booleans only as derived helpers if other code reads them
(`mWebPageReady == (state==REVEALED)`), updated inside `setWebState(state, reason)`.
`setWebState` is the **only** place that: sets overlay visibility/alpha, stage text
(deduped), arms/cancels timers, logs `web state A->B reason=… attempt=…` (never codes/
passwords/tokens).

- `INSTALLER`: `installed` file absent; overlay gone (existing behavior).
- `STARTING`: installed, no valid `web-ready` identity. Stage "Starting…".
- `PAIRING`: loading a pair URL. `LOADING`: loading root. Both → `VERIFYING` on
  main-frame finish (or immediately if finish already fired).
- `VERIFYING`: probing DOM (§6) every 500 ms; deadline 12 s.
- `REVEALED`: overlay faded out; monitor probe every 2 s for first 30 s, then 5 s;
  also probe on `onResume`, `onPageFinished`, `doUpdateVisitedHistory`.
- `DEGRADED`: bad markers seen while revealed (or verify failed): cover instantly,
  run repair ladder (§5.3). Transient — immediately transitions to
  PAIRING/LOADING/AWAITING_REPAIR/NATIVE_ERROR.
- `AWAITING_REPAIR`: repair request written, waiting for ack/new pair/ready identity;
  deadline 15 s per attempt.
- `NATIVE_ERROR`: bounded ladder exhausted; native card (in loading overlay) with
  Retry button (resets ladder, writes repair request) + one-line reason + "server:
  ready/not ready". Back still minimizes. This is the only non-SPA terminal state.

### 5.2 Transitions / timings
| From | Event | To | Notes |
|---|---|---|---|
| any covered | `installed` gone | INSTALLER | existing |
| STARTING | ready identity appears | PAIRING if fresh pair else LOADING | pair preferred |
| PAIRING/LOADING | main-frame finish | VERIFYING | probe at +300 ms, then 500 ms |
| PAIRING/LOADING | no finish in 15 s | DEGRADED | reason=load-timeout |
| VERIFYING | strong-good ×2 consecutive (≥500 ms apart) | REVEALED | fade 220 ms; mark paired; flush cookies; clear pair from history (§5.4) |
| VERIFYING | weak-good ×3 over ≥3 s, no bad | REVEALED | monitor protects (§6) |
| VERIFYING | bad markers (1 probe; these strings are unambiguous) | DEGRADED | reason=connect/no-server/mobile-nav |
| VERIFYING | 12 s unknown/empty | DEGRADED | reason=verify-timeout; **never** confirm |
| REVEALED | bad markers ×2 consecutive probes (≥1.5 s apart), or 1× no-server **and** ready file gone | DEGRADED | single transient toast must not cover a working app; mobile-nav alone needs the ×2 |
| REVEALED | ready identity changes (restart) / fresh pair | PAIRING/LOADING | cover first, then load (existing intent, now verified) |
| REVEALED | ready file gone >3 s (2 polls) | STARTING | cover; stopLoading; don't trust stale page |
| DEGRADED | ladder step (§5.3) | PAIRING/LOADING/AWAITING_REPAIR/NATIVE_ERROR | |
| AWAITING_REPAIR | new pair identity | PAIRING | even if ack missing |
| AWAITING_REPAIR | ack + new ready identity, no pair | LOADING | |
| AWAITING_REPAIR | 15 s, attempts left | DEGRADED (next ladder step) | |
| NATIVE_ERROR | Retry tapped / fresh pair+ready appears | AWAITING_REPAIR / PAIRING | auto-recover if scripts fix it |

Poll cadence: file poll 500 ms while covered, 2 s while revealed. DOM monitor as above.
All deadlines `SystemClock.elapsedRealtime()`. Poll/monitor runnables check a
`mWebResumed` flag before reposting (fixes §3.8.1); `onPause` removes **all** web
callbacks (poll, retry, probe, timers), `onResume` re-arms per current state and forces
an immediate probe if REVEALED + a file poll. `onDestroy` bumps generation, removes all
callbacks, flushes cookies, then destroys.

### 5.3 Repair ladder (per incident; reset after 60 s stable REVEALED)
Backoff between steps: 1 s, 2 s, 4 s, 8 s, 15 s cap (±20 % jitter).
1. Reload root once (covers transient fetch failure / cookie landed late).
2. Write repair request `action=repair-pair` → scripts republish fresh pair + ready;
   load pair when identity changes.
3. Write repair request `action=restart-service` → scripts restart managed service
   (or fallback serve), republish pair + ready; load pair.
4. Native error card. Retry button restarts ladder at step 2.
Main-frame network errors enter the ladder at step 1 but skip root-reload if
`web-ready` is absent (go STARTING). Auth failure (2 challenges in one load, or wrong
host) enters at step 2 with reason=auth — and poll must **not** reload while in
AWAITING_REPAIR/NATIVE_ERROR (fixes §3.6.2 loop: gate poll's reload branches on state).
Renderer death: recreate view, enter ladder at step 1 (root; token persists), step 2
if pairing was unconfirmed; ≥3 renderer deaths in 5 min ⇒ NATIVE_ERROR with Retry
(recreate on tap). If recreation throws, keep a null view + NATIVE_ERROR, never a
corpse reference.

### 5.4 Identity & load mechanics
- `pairIdentity = SHA-256(pairUrl)` (hex, first 16 chars for logs; store full hash in
  prefs as `last_pair_hash`, plus `last_attempted_pair_hash` persisted **before**
  loading). Fresh = hash differs from both attempted-in-this-incident and confirmed.
  Same-mtime republication now works; consumed-code reload after process death doesn't.
- `readyIdentity = SHA-256(web-ready content)`; scripts add `boot_id=<random>` line to
  `web-ready` on each publish so identity changes even within one second. Restart
  detection compares identity, not mtime. (Keep mtime as a cheap change pre-check.)
- Pair load forces a document load and bypasses shell cache:
  `http://127.0.0.1:4096/?boot=<pairHash8>#pair=CODE` — **verify against the real
  binary** that a query before the fragment doesn't break SPA boot/redemption; if it
  does, fallback: `loadUrl("about:blank")`, on its finish load the pair URL. Root
  reloads similarly use `?boot=<readyHash8>` only for the first load after a restart,
  then plain root (avoid polluting SPA routing/history on every reload).
- After REVEALED from a pair load: `webView.clearHistory()` is too blunt if the SPA
  already pushed in-app entries; instead check `copyBackForwardList()`: on Back, if
  the previous entry URL `isPairUrl` or is `/auth/connect`, skip it (go back twice or
  minimize if nothing else). Simpler acceptable v2.6.0: `clearHistory()` immediately on
  first confirm (history at that point is just boot entries), then SPA builds its own.
- Pin origin: `isLocalWebUrl` → scheme http, host `127.0.0.1`, port 4096 (allow
  default-port only if scripts ever publish it — they don't). Auth handler proceeds
  only for that host:port, max 2 per load generation, then cancel + ladder step 2.
- `restoreState`: restore only into VERIFYING (never REVEALED); discard restored state
  if a fresh pair is pending or ready identity changed since save (store identity in
  the saved bundle); don't `saveState` unless REVEALED and last probe was good.
  Simplest safe option: drop restore entirely and boot-load root/pair behind overlay —
  the SPA is local and fast; history loss on rotation is minor vs. resurrecting error
  pages. Recommend drop, keep bundle only for the ready identity.

### 5.5 Repair-request file contract (Java → scripts)
Java writes `$HOME/.opencode-apk/web-repair-request` atomically (tmp in same dir +
rename, mode 600), debounced: one outstanding request, min 10 s between writes unless
ladder step escalates:
```
version=1
id=<elapsedRealtime>-<counter>        # unique per request
action=repair-pair|restart-service
reason=connect|no-server|mobile-nav|verify-timeout|load-timeout|main-frame|auth|renderer
attempt=<1..3>
requested_at=<epoch ms>
pair_hash=<first 16 of sha256 of last pair url, or none>
ready_hash=<first 16, or none>
```
No pair code, no password, no token — ever. Scripts (watchdog monitor loop; currently
`sleep 5` health check — change to 1 s tick, health probe every 5th tick): if request
`id` ≠ id in `web-repair-ack`, act:
- `repair-pair`: if healthy, `web_pair_publish` + rewrite `web-ready` (new `boot_id`);
  if unhealthy, fall through to normal restart path. Write ack
  `id=… action=repair-pair result=ok|failed at=<epoch>`.
- `restart-service`: stop service / kill stale serve, start, wait health, publish pair
  + ready, write ack. Rate-limit in scripts too: ignore `restart-service` if last
  restart <30 s ago (ack `result=rate-limited`); Java then waits for identity change
  or its 15 s deadline.
- Clear/ignore stale requests at watchdog start (ack them `result=stale` or delete);
  exclude `web-repair-request`/`web-repair-ack` from vault/backup like pair/password.
Java watches ack + pair/ready identity in the normal poll; ack alone never reveals —
only DOM verification does.

### 5.6 Error-callback hygiene
- `onReceivedError`: ignore `ERR_ABORTED` when a newer load generation exists; ignore
  non-main-frame; only `ERR_CONNECTION_REFUSED/TIMED_OUT/HOST_LOOKUP/IO` etc. on the
  pinned origin enter the ladder; others log + verify-probe.
- `onReceivedHttpError`: main-frame 401/403 ⇒ auth path (ladder step 2 after auth
  handler exhausts); 404/5xx ⇒ DEGRADED reason=main-frame. Don't double-enter ladder
  if already covered/repairing for the same generation.
- `onReceivedSslError`: cancel + DEGRADED (should never happen on pinned http origin).
- `shouldOverrideUrlLoading`: main-frame + http/https external ⇒ external intent;
  subframe external ⇒ block (`return true`, no intent); non-http(s) schemes ⇒ block
  except `mailto:`/`tel:` main-frame if desired.
- Add `onConsoleMessage` (log level + first 200 chars), `onProgressChanged` (feed
  loading UI progress if wanted), `doUpdateVisitedHistory` (trigger monitor probe).

## 6. DOM probe (exact JS)

One probe for VERIFYING and REVEALED-monitor. Caps text work, returns a pipe token:
`bad:<kind>` | `good:strong` | `good:weak` | `unknown`. Normalize: lowercase, collapse
whitespace, unify apostrophes (`’`→`'`).

Bad markers (any ⇒ bad; check in order):
`no opencode server found`, `start opencode desktop`, `opencode serve --service`,
`connect to a server`, `couldn't load mobile navigation` (kind=mobile-nav; in REVEALED
needs ×2, §5.2), `check your connection and try again` (only with one of the above or
a Retry button — too generic alone), `failed to connect to server`,
`connection to server failed`, `server unavailable`. Do **not** use bare `retry` /
`reconnect` as bad (legit in-app UI).

Strong-good: visible composer (`textarea`, `[contenteditable="true"]`, or text input
with a message-like placeholder) **and** (visible `nav`/`aside`/`[role=navigation]`
**or** capped text length > 40) **and** no bad. Weak-good: no bad, capped text > 120,
≥5 visible interactive elements (`button,a,input,textarea,[role=button]`).
Also return `tokenKey=0|1`: any `localStorage` key matching `/token|auth|session|pair/i`
(boolean only, never the value) — useful diagnostic; do not gate reveal on it (key
names may change), but log it on verify-failure.

```js
(function(){try{
  var b=document.body; if(!b) return 'unknown';
  var t=(b.innerText||'').slice(0,8000).toLowerCase()
        .replace(/[’‘]/g,"'").replace(/\s+/g,' ');
  var bad=[['no opencode server found','no-server'],
           ['start opencode desktop','no-server'],
           ['opencode serve --service','no-server'],
           ['connect to a server','connect'],
           ["couldn't load mobile navigation",'mobile-nav'],
           ['failed to connect to server','connect'],
           ['connection to server failed','connect'],
           ['server unavailable','no-server']];
  for(var i=0;i<bad.length;i++) if(t.indexOf(bad[i][0])>=0) return 'bad:'+bad[i][1];
  function vis(el){if(!el)return false;var r=el.getBoundingClientRect();
    return r.width>0&&r.height>0;}
  var comp=b.querySelector('textarea,[contenteditable="true"],input[type="text"]');
  var nav=b.querySelector('nav,aside,[role="navigation"]');
  var inter=b.querySelectorAll('button,a,input,textarea,[role="button"]').length;
  if(vis(comp)&&(vis(nav)||t.length>40)) return 'good:strong';
  if(t.length>120&&inter>=5) return 'good:weak';
  return 'unknown';
}catch(e){return 'unknown';}})()
```
Caveat: `innerText.slice` still forces layout of the whole body. If monitor probes
cause jank with long chats, scope to `main,[role=main],dialog` + toast containers
first and fall back to body only in VERIFYING. Validate selectors against the real SPA
once (composer/nav presence on session + home screens); adjust strong-good if a screen
legitimately lacks a composer — weak-good + monitor is the safety net either way.

## 7. Loading overlay / reveal polish (exact)
- `loadingBox`: `MATCH_PARENT × WRAP_CONTENT`, gravity center, padding 32 dp
  horizontal; title/sub `MATCH_PARENT`, `Gravity.CENTER`, title `maxLines=2`,
  sub `maxLines=3`, both `ellipsize=END`, `includeFontPadding=false`. Nothing can
  overflow both sides again at any font scale. (New theme/font/animation per UI
  subagent; state machine only requires deduped `setText` — update text only when the
  stage string actually changes, so animations aren't restarted by poll ticks.)
- Loading overlay: `setClickable(true)`, `setFocusable(true)`, consume touches
  (blocks blind taps to covered SPA, §3.2); `importantForAccessibility` yes, stage
  text as live region polite.
- Reveal: `overlay.animate().alpha(0).setDuration(220)` then `GONE` + alpha reset 1;
  cover: cancel animator, alpha 1, `VISIBLE` immediately. Guard animator callbacks
  with state generation.
- Move `mWebOverlay` out of the 3 dp-margined relative layout (add to the root
  `activity_termux_root_view` or set margins 0 in web mode) for true edge-to-edge;
  unify backgrounds to theme black; WebView overscroll never, scrollbars off (§3.10).
- Settings: `setLoadWithOverviewMode(false)`, zoom off (or keep built-in zoom but
  `setDisplayZoomControls(false)` already; decide once — recommend off),
  `setMixedContentMode(NEVER_ALLOW)` pending SPA asset check, third-party cookies off,
  keep DomStorage on, database off (deprecated, unused), cache default + boot
  cache-bust (§5.4). Restore terminal soft-input mode in `hideWebOverlay()`.

## 8. Integrator checklist / tests
Code: enum + `setWebState`; probe (§6) replacing `scheduleConnectCheck`; monitor
runnable; ladder + repair writer; identity hashes; origin pinning; auth pinning +
per-load cap; error hygiene; restore drop-or-verify; renderer reset + bound; lifecycle
callback ownership; overlay layout/clickable/fade; settings (§7); console/progress
logging. Scripts: repair-request handling + ack + `boot_id` in `web-ready` + 1 s
monitor tick + vault exclusions (§5.5) — coordinate with backend subagent; the Java
side must tolerate old scripts (no ack ⇒ deadline ⇒ next ladder step ⇒ native card).

Sim/unit scenarios (extend existing e2e sim): skeleton→no-server at +3 s stays covered
then repairs; no-server text never confirms; restore of error page never reveals;
awaiting-pair writes repair request and pairs on new identity; same-mtime new pair code
is loaded; fragment-only pair load forces document load; auth loop impossible (poll
gated); post-reveal degradation re-covers within 2 probes; transient mobile-nav toast
×1 does not cover, ×2 does; renderer death ×3 ⇒ native card; ladder exhaustion ⇒
native card, Retry recovers; loading text unclipped at fontScale 1.3 + display zoom;
back never lands on pair/connect; keyboard resize doesn't reveal covered page.

## 9. Bottom line
v2.5.0 verified "not the connect page" for 1.6 s and then trusted the SPA forever,
with no way to ask the scripts for a fresh pair — the screenshot is the inevitable
result, not an edge case. v2.6.0 needs positive-proof verification, continuous
monitoring with instant re-cover, content-hash identities, a bounded repair ladder
driven by a `web-repair-request` file, and a native error card as the only terminal
failure UI. With those, the connect/no-server/mobile-nav pages can never be the
user-facing state: worst case is the native loading/error screen while repair runs.
