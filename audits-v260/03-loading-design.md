# 03 — Loading / connecting UI design (v2.6.0)

Scope: design only, no code edits. Anchors verified in tree:
`TermuxActivity.java:1523–1565` (`setupOpenCodeWebOverlay`, current loading box),
`:1786–1791` (`showWebLoading`), `:1796–1809` (`onWebPageConfirmed`, overlay lift),
`build_v222.py` surgical constraints, `run.sh:617–850` installer dashboard.
Device screenshots: (1) clipped "Pairi / Conne", (2) SPA "No OpenCode server found"
page leaking through — the second is a backend/pairing bug owned by other agents;
this design only guarantees the native overlay never lifts onto it and never clips.

## 0. Decisions up front

| Question | Decision |
|---|---|
| App name | **"OpenCode"** (drop "CLI"). The app opens OpenCode Web; "CLI" now describes only the hidden `oc cli` mode. Package `com.termux`, `sharedUserId`, signing cert: **unchanged** (install-over depends on them). |
| Theme | Pure black `#000000` everywhere (overlay, WebView bg, window bg, status/nav bars), Vercel/Geist neutrals, **no violet accent** on this surface. White is the only accent; red/green appear only in error/done states. |
| Font | Claude's fonts are proprietary and cannot be bundled (§5). Ship **Geist Sans + Geist Mono** (Vercel, OFL) for status/UI and **Newsreader 500** (OFL serif, Claude-like editorial voice) for the wordmark only. Total subsetted cost ≈ 53 KB. |
| Motion | One shimmer sweep across the status text + one indeterminate thin progress segment + stage crossfades. Nothing bounces, nothing spins. A stock Material `ProgressBar` spinner is the single most "vibe-coded" element on the current screen — delete it. |
| Layout bug | Root cause of clipping: `loadingBox` is `WRAP_CONTENT` centered in a `FrameLayout`; a subtext wider than the screen makes the box wider than the screen and it clips symmetrically on both sides. Fix is structural (§2), not shorter strings. |

## 1. What "polished, not vibe-coded" means here (design rules)

1. **Restraint**: one wordmark, one status line, one sub line, one 2dp progress
   line, one mono footer. No cards, no gradients-as-decoration, no emoji, no
   spinner, no drop shadows, no colored glow. Vercel's surfaces are black,
   hairline borders (`#262626`), tight tracking, small mono labels.
2. **Truthful progress**: three real stages already exist in code
   (Starting → Pairing → Opening). Show them as a quiet step indicator instead
   of pretending a percentage. Never show fake %.
3. **No layout shift**: every text slot has a fixed height; stage changes
   crossfade in place. The current screen jumps because text length changes
   box size. Fixed slots = zero glitch.
4. **No repeated animation restarts**: `showWebLoading()` is called from the
   1s poll loop and many client callbacks with identical strings. The new
   implementation must dedupe identical stage+subtext and do nothing.
5. **Black continuity**: launcher splash (window bg) → installer (terminal) →
   loading overlay → SPA. Every handoff is black-on-black with a fade, so
   there is never a white/grey flash frame. Current `#0C0C0C` vs SPA/terminal
   blacks already causes a visible step; unify on `#000000`.

## 2. Layout — exact spec (programmatic Java, zero new resources)

All views constructed in `setupOpenCodeWebOverlay()` as today. No XML, no
drawables, no `R.*` references beyond what already exists (see §7 for why).

```
FrameLayout mWebLoadingOverlay            MATCH_PARENT × MATCH_PARENT, bg #000000
├─ DotGridView (custom, static)           MATCH_PARENT (draws once, §3)
├─ LinearLayout column                    MATCH_PARENT × WRAP_CONTENT,
│                                         gravity CENTER (optical: top padding
│                                         offset so block center ≈ 46% height),
│                                         padding L/R 32dp
│   ├─ TextView wordmark "OpenCode"       MATCH_PARENT, center, Newsreader 500,
│   │                                     32sp, #FAFAFA, letterSpacing -0.01
│   ├─ View spacer                        10dp
│   ├─ TextView eyebrow "LOCAL SERVER"    MATCH_PARENT, center, Geist Mono 400,
│   │                                     11sp, #737373, letterSpacing 0.18
│   ├─ View spacer                        36dp
│   ├─ TextView status (mWebLoadingText)  MATCH_PARENT, center, Geist 500,
│   │                                     15sp, #EDEDED, fixed height 22dp,
│   │                                     maxLines 1, ellipsize END
│   ├─ TextView sub (mWebLoadingSubText)  MATCH_PARENT, center, Geist 400,
│   │                                     13sp, #A1A1A1, fixed height 40dp
│   │                                     (2 lines @ ~20dp), maxLines 2
│   ├─ View spacer                        28dp
│   ├─ ProgressLineView (custom)          160dp × 2dp, centered (gravity
│   │                                     CENTER_HORIZONTAL), track #1A1A1A,
│   │                                     segment #FAFAFA (§4)
│   ├─ View spacer                        24dp
│   └─ LinearLayout steps (horizontal)    WRAP_CONTENT centered, 3 mono labels
│                                         11sp: "01 Start" "02 Pair" "03 Open",
│                                         16dp gaps; active #FAFAFA,
│                                         done #A1A1A1 with "✓" prefix swap,
│                                         pending #525252
└─ TextView footer                        MATCH_PARENT, gravity BOTTOM|CENTER,
                                          paddingBottom 28dp, Geist Mono 400,
                                          11sp, #525252,
                                          "127.0.0.1:4096 · on-device"
```

Anti-clip rules (the screenshot-1 fix, non-negotiable):
- Column is `MATCH_PARENT` wide with 32dp side padding — never `WRAP_CONTENT`.
- Every `TextView` is `MATCH_PARENT` wide, `Gravity.CENTER`, wraps normally.
- Status `maxLines=1` + ellipsize; sub `maxLines=2`. Long strings wrap/trim
  inside the padding instead of widening the box.
- Test at fontScale 1.3 and smallest width 320dp: sub slot 40dp may need
  `minHeight` instead of fixed height at large font scales — use
  `setMinHeight(40dp)` + `setMaxLines(2)` so it grows downward only, and put
  the progress line *below* with margin so growth never overlaps. (Block is
  vertically centered, so growth shifts the block by half the delta — with
  minHeight the common case is zero shift.)
- Landscape / split-screen: same column; hide footer + eyebrow when height
  < 480dp (check `getResources().getConfiguration().screenHeightDp` at build
  and on config change — activity already handles `configChanges`, so
  re-evaluate in `onConfigurationChanged` or simply always keep footer; it is
  bottom-pinned and cannot collide with the centered block except in very
  short windows).

Colors (Vercel dark tokens, exact):
`bg #000000 · fg #FAFAFA · fg-2 #EDEDED · secondary #A1A1A1 · muted #737373 ·
faint #525252 · border #262626 · track #1A1A1A · error #F87171 · done #4ADE80`
(done green used only for the ✓ in steps/success, never as decoration).

System bars: in `setupOpenCodeWebOverlay` (and ideally `onCreate`) set
`getWindow().setStatusBarColor(0xFF000000)`, `setNavigationBarColor(0xFF000000)`,
and clear `SYSTEM_UI_FLAG_LIGHT_STATUS_BAR` so icons stay white. Also
`mWebOverlay.setBackgroundColor(0xFF000000)` and
`webView.setBackgroundColor(0xFF000000)` (replace both `0xFF0C0C0C`).
Window background itself comes from the theme resource — cannot change
surgically; mitigate the cold-start flash by setting
`getWindow().setBackgroundDrawable(new ColorDrawable(0xFF000000))` first thing
in `onCreate`. The pre-`onCreate` splash frame is whatever the theme gives;
if it is already dark (Termux DayNight), fine — verify on device, do not
patch `resources.arsc` styles for this.

Overlay must swallow touches: `setClickable(true)`, `setFocusable(true)` on
`mWebLoadingOverlay` so taps don't reach the WebView behind it.

## 3. Background texture (subtle, static, cheap)

`DotGridView extends View`, drawn once (no `invalidate()` in animation loop —
it is a sibling *below* the column, so progress animation never redraws it):
- Dots: radius 1dp, spacing 24dp, color `#FFFFFF` alpha 0x0A (≈4%), only
  within a radial mask centered at 50%/46% fading to 0 at 55% of width —
  implement by per-dot alpha from distance, precomputed in `onSizeChanged`
  into a float array; `onDraw` just loops `drawCircle`. ~600 dots max.
- Optional center glow: one `RadialGradient` circle, white alpha 0x08 → 0,
  radius 45% width, drawn under dots. Keep it barely visible; if it reads as
  a "glow effect" on device, halve alpha. Vercel uses grid + very faint glow;
  the line between polished and vibe-coded is exactly this alpha.
- No grid lines (hairline grid reads busy on a phone), no noise bitmap.

## 4. Animation spec (the "moving text")

Three motions, all `ValueAnimator`/`ViewPropertyAnimator`, all cancelled when
overlay hides or activity pauses/destroys. Respect reduced motion: if
`Settings.Global.ANIMATOR_DURATION_SCALE == 0`, skip shimmer/segment loops,
keep crossfades instant.

1. **Entry** (once per overlay show-from-hidden, never on poll repeats):
   column alpha 0→1, translationY 8dp→0, 450ms, `DecelerateInterpolator(1.5)`.
   Wordmark/eyebrow stagger +60ms via `setStartDelay` on two sub-animators,
   or animate column as one piece (simpler, still polished). One piece.
2. **Status shimmer** (the requested moving text): `LinearGradient` shader on
   the status `TextView`'s paint, colors `[#8A8A8A, #FAFAFA, #8A8A8A]`,
   tile `CLAMP`, width = measured text width. `ValueAnimator` 0→1, 1800ms,
   `LinearInterpolator`, repeat infinite with 400ms pause between sweeps
   (use `setRepeatCount(INFINITE)` + keyframe hold, or restart via listener
   with `postDelayed`). Each frame: `matrix.setTranslate(-w + 2w*t, 0)`,
   `shader.setLocalMatrix(matrix)`, `invalidate()`. Rebuild shader when text
   changes (width changes). Guard: if text width 0, skip. This reads as light
   moving through the words — exactly the Claude/Vercel loading feel — and
   unlike animated dots it never changes layout width.
   Do **not** animate trailing dots ("Pairing.", "Pairing..") — width jitter
   is a glitch tell. The ellipsis in stage strings can stay static or be
   dropped; recommend dropping "…" from stage titles (shimmer already says
   "in progress"): "Starting server", "Pairing automatically",
   "Loading OpenCode". Keep strings short enough for one line at 15sp/320dp.
3. **Progress segment**: `ProgressLineView` draws track rounded rect
   (radius 1dp) + segment 48dp wide, white, alpha fading at both ends of
   travel. Animator 1400ms, `AccelerateDecelerateInterpolator`, segment x
   from -48dp to 160dp, repeat infinite. `onDraw` only; `invalidate()` from
   animator update. 2dp tall, 160dp wide — a hairline, not a bar.
4. **Stage crossfade**: on real stage change, status+sub fade out 140ms
   (alpha→0, translationY→-4dp), swap text, fade in 200ms (from +4dp).
   Steps row updates instantly at swap moment (active label color animates
   via `ArgbEvaluator` 250ms if integrator wants; instant is fine).
5. **Exit** (in `onWebPageConfirmed`, replacing instant `GONE`): overlay
   alpha 1→0, 260ms, `AccelerateInterpolator`, then `GONE` + cancel loop
   animators + reset alpha to 1 for next show. WebView is already painted
   and verified behind it (existing DOM check), so the fade reveals the real
   app — this single change removes the hard-cut glitch feel. If a re-pair
   happens later, overlay re-enters with entry animation.

Lifecycle hygiene (glitch prevention): keep animator refs in fields;
`startLoadingAnimations()` / `stopLoadingAnimations()` idempotent;
stop in `onPause` (if overlay visible, restart in `onResume`), stop on hide
and `onDestroy`. A leaked infinite animator invalidating a detached view is
a battery bug. Renderer-death WebView recreation must not rebuild the overlay
(it doesn't today — keep it that way).

Accessibility: `mWebLoadingText.setAccessibilityLiveRegion(POLITE)` so stage
changes are announced once (dedupe prevents spam); shimmer/segment are
decorative — `IMPORTANT_FOR_ACCESSIBILITY_NO` on grid/progress/steps/footer.

## 5. Font — "Claude font" reality + open alternatives (verified)

**Claude's fonts cannot be bundled.** Anthropic's current faces (Anthropic
Sans / Serif / Mono) are bespoke and proprietary with no public license;
the earlier pairing (Styrene — Commercial Type; Tiempos/Copernicus — Klim)
is commercial retail. Any "download Claude font" file is pirated. Do not ship.

Measured 2026-12-23 by downloading to `/tmp` (not added to project):

| Font | Role | License | Full variable TTF | Static subset* |
|---|---|---|---|---|
| Geist Sans (Vercel) | status, sub, buttons | SIL OFL 1.1 | 169,056 B (`Geist[wght].ttf`, wght axis) | 400: 13,056 B · 500: 13,080 B · 600: 13,080 B |
| Geist Mono (Vercel) | eyebrow, steps, footer | SIL OFL 1.1 | 171,948 B | 400: 8,564 B · 500: 8,584 B |
| Newsreader (Production Type) | wordmark (Claude-like serif) | SIL OFL 1.1 | 451,664 B (opsz+wght) | 500 @opsz32: 18,652 B |
| Source Serif 4 (Adobe) | serif alternative | SIL OFL 1.1 | 1,209,508 B | 400: 24,288 B |
| Inter | sans alternative | SIL OFL 1.1 | 876,576 B | — (Geist wins: it *is* the Vercel face) |

\* Static instance (fontTools `instancer`) + subset to
`A–Z a–z 0–9 space .·—–-…✓✗◆↓:/()%'`. Integrator must subset to the *final*
string set (all stage/error/button strings + digits) and re-measure; budget
stays < 70 KB total for Geist 400+500, Geist Mono 400, Newsreader 500.

Real source URLs (verified HTTP 200):
- `https://github.com/google/fonts/raw/main/ofl/geist/Geist%5Bwght%5D.ttf`
- `https://github.com/google/fonts/raw/main/ofl/geistmono/GeistMono%5Bwght%5D.ttf`
- `https://github.com/google/fonts/raw/main/ofl/newsreader/Newsreader%5Bopsz,wght%5D.ttf`
- Upstream: `https://github.com/vercel/geist-font` (OFL-1.1, releases ship
  static TTF/OTF/WOFF2). Prefer pinning a release + recording SHA-256 in the
  build script over tracking `main`.

Rules that matter:
- **WOFF2 does not work** with Android `Typeface` — ship TTF (subsetted
  static instances). Variable TTF + `fontVariationSettings` needs API 26+;
  static instances work on minSdk 21 and are smaller. Ship statics.
- OFL: embedding/redistribution allowed, font not sold standalone, license +
  copyright must travel with it → include `assets/fonts/OFL.txt` (Geist +
  Newsreader notices). Neither family declares a Reserved Font Name in its
  OFL header (checked), so subsetting under the same name is permitted;
  still, name files clearly (`Geist-Medium-subset.ttf`).
- Why Newsreader for the wordmark: Claude's identity cue is a warm editorial
  serif at display size, weight ~400–500, tight tracking. Newsreader at
  32sp/500/opsz32 gives that cue honestly. Source Serif 4 is a fine fallback
  (heavier, more "document"). If Arsham prefers pure Vercel, swap wordmark to
  Geist 600 28sp letterSpacing -0.02 — one-line change, design holds.
- Fallback chain (asset missing/corrupt must never crash or blank):
  `try { Typeface.createFromAsset(...) } catch (Throwable) { fallback }`
  with fallbacks `sans-serif` / `sans-serif-medium` (status),
  `monospace` (mono labels), `serif` (wordmark). Cache typefaces in static
  fields, load once in `setupOpenCodeWebOverlay`, never per poll.
  `setLetterSpacing` is API 21+ — safe. Fake-bold off; use real 500 instance.

## 6. States: stages, slow, error/retry

Stage mapping (keep existing `showWebLoading(String, String)` signature —
many call sites; map inside by prefix, or add an enum overload and migrate
call sites if integrator prefers; do not change call-site *behavior*):

| Existing call | Step | Status | Sub |
|---|---|---|---|
| "Starting server…" | 01 Start | Starting server | Local server is starting on this device |
| "Pairing automatically…" | 02 Pair | Pairing automatically | Connecting this app to your local server |
| "Loading OpenCode…" | 03 Open | Loading OpenCode | Opening your workspace |

Copy rules: sentence case, no exclamation, no "please wait", sub ≤ ~48 chars
so it fits 2 lines at 320dp/13sp. Dedupe identical (stage, sub) pairs.

Escalation (new; today it waits forever with no feedback — screenshot 2 is
what users eventually see when pairing fails):
- **0–20s**: normal.
- **20–60s**: sub swaps (crossfade) to "Still starting — first launch can
  take a minute". Steps unchanged. Timer starts when overlay shows from
  hidden; reset on stage advance.
- **>60s or hard error**: error state replaces column content (same column,
  crossfade): wordmark stays; status becomes "Couldn't connect" (Geist 500
  17sp `#FAFAFA`, shimmer off), sub becomes the reason in plain words
  (e.g. "The local server didn't answer. It keeps retrying in the
  background."), progress segment stops (track only), steps dim to faint,
  and two buttons appear: **Retry now** (white bg `#FAFAFA`, black text,
  Geist 500 14sp, height 44dp, radius 999dp pill or 8dp — Vercel uses both;
  pick 999 for primary CTA, padding L/R 20dp) and **View logs** (transparent,
  1px `#262626` border, `#EDEDED` text, same size). Buttons are
  `TextView`+`GradientDrawable` background, programmatic, `MATCH_PARENT`
  width capped by column padding, 10dp apart, stacked vertically.
- Wiring honesty: "Retry now" must call the *existing* recovery path
  (re-poll / reload pair URL — integrator + backend agents own which), and
  "View logs" reveals the terminal only if that mechanism still exists
  safely post-v2.4.1 (terminal toggle was removed per Arsham). If logs can't
  be shown without resurrecting the toggle, ship Retry only — a dead button
  is worse than one button. Background auto-retry continues regardless;
  if it succeeds, overlay exits normally from error state too.
- Never lift overlay onto the SPA connect/error page (existing DOM check is
  the guard; error state is native, so screenshot-2 page stays hidden).

## 7. Surgical-APK constraints (verified in `build_v222.py`)

- **No new resources.** Never re-link with aapt2 (v2.2.0/2.2.1 lesson: arsc
  IDs shift, dex `R` classes stale, app won't open). Everything above is
  programmatic views + `Canvas` + hex colors → zero resource IDs, zero `R`
  refs. Custom view classes become new inner classes in classes7.dex — the
  gate checks inner-class count ≥ threshold, adding is fine; avoid lambdas
  if the dex pipeline's desugaring is unproven — use anonymous classes to
  match existing style. All APIs used are API ≤21 except none; no
  `fontVariationSettings`, no `Html`, no vector drawables.
- **Fonts are assets, and assets are new zip entries.** Today `assemble()`
  only *replaces* entries present in the v2.1.0 base and raises on unknown
  replacements; `ALLOWED_ADDED` = signature files only. Integrator must
  extend the build deliberately:
  1. Add an `additions` map: `assets/fonts/Geist-Regular.ttf`,
     `Geist-Medium.ttf`, `GeistMono-Regular.ttf`, `Newsreader-Medium.ttf`,
     `OFL.txt` (source tree: `termux-app/app/src/main/assets/fonts/`).
  2. Append additions after base entries (before signing; relative-order gate
     compares common entries only, so appending preserves it), DEFLATED.
  3. Whitelist exactly those paths in `ALLOWED_ADDED`; add a gate asserting
     each font entry exists, size < 100 KB, and starts with TTF magic
     (`00 01 00 00`). `--strict-assets` should compare fonts to source tree
     like run.sh/inside.sh.
  4. `zipalign -f -p 4` then sign, as today. Assets need no page alignment
     (only `.so`); DEFLATED TTFs are read via `AssetManager` fine.
  Risk assessment: **low**. Assets are not resources; no ID space, no arsc,
  no manifest change. `Typeface.createFromAsset(getAssets(), "fonts/…")`
  is the standard path. The only real risk is forgetting the whitelist/gate
  update and shipping a build that fails self-verify — which fails loudly,
  not silently. Fallback (§5) covers runtime absence anyway.
  Zero-risk alternative if integrator refuses build changes: system fonts
  (`sans-serif-medium` + `serif` + `monospace`) with identical layout/motion.
  It will look ~85% as good. Embedding is recommended; 53 KB on a 37.9 MB APK
  is noise.
- **Rename to "OpenCode"**: label is `@string/application_name`
  (`TERMUX_APP_NAME="OpenCode CLI"` in `app/build.gradle:56`, baked into
  `resources.arsc`; 13 UTF-8 occurrences of "OpenCode CLI" in arsc = locale
  variants). Options, safest first:
  1. **Manifest literal**: extend the existing AXML patcher (it already
     rebuilds the string pool for `usesCleartextTraffic`) to set
     `<application android:label>` and TermuxActivity `android:label` to a
     literal pooled string `"OpenCode"` (typed value type `0x03` instead of
     reference `0x01`). Launcher + recents + app info show "OpenCode".
     Other surfaces referencing the string resource (settings title,
     shortcuts, notifications) may still say "OpenCode CLI" — audit and
     accept or patch those labels the same way where they're manifest attrs.
  2. Patch arsc global string pool entries in place — shorter string in a
     length-prefixed UTF-8 pool entry is doable but touches the file whose
     one-u32 patch is currently the only sanctioned change; higher risk,
     needs its own gate (badging label check). Only if (1) leaves visible
     "CLI" somewhere Arsham cares about.
  Either way: update source `build.gradle` placeholder to `"OpenCode"` for
  future Gradle builds, update `run.sh` banners/dashboard title
  ("OpenCode Web" → "OpenCode"), and add a badging gate:
  `application-label:'OpenCode'`. Do **not** rename package, sharedUserId,
  vault paths, or `~/opencodefiles` — mechanism, not branding.
- Version bump 2.5.0→2.6.0 already requires touching the same-length
  versionName patch logic (`"2.6.0"` is same length — fine) and
  `VERSION_CODE_NEW=2600`; not this agent's call, flagging only.

## 8. Installer continuity (first launch, terminal dashboard)

The installer is a terminal surface (`run.sh ui_dashboard`), so continuity is
palette + vocabulary + type rhythm, not shared views:
- Recolor: violet accent `#A78BFA` (167,139,250) → white `#FAFAFA` for
  active/done marks; dim `#71717A` stays; bar fill white on track `#262626`
  (63,63,70 is close — set exactly 38,38,38); remove the `◆` violet diamond,
  header becomes `OpenCode` bold + dim `v2.6.0 · one-time setup`.
  Keep braille spinner (terminal-appropriate), keep stage list, %, elapsed/
  ETA, download line, "safe to close" lines — mechanism untouched.
- Same stage words as loading screen where they overlap ("Starting server"
  etc. at handoff), success screen: `✓ Setup complete` white/green-check
  only, then black → loading overlay entry animation. The handoff moment
  (installer done → overlay) must be black-to-black: ensure terminal
  background is `#000000` (Termux color scheme) so there's no grey step.
- Terminal font: leave as-is (user's Termux font setting); do not force a
  font file into `~/.termux` for branding — mechanism risk, low payoff.
  Mono labels in the native screen already rhyme with the terminal.

## 9. Integrator checklist

1. `TermuxActivity.setupOpenCodeWebOverlay`: rebuild overlay per §2–§4;
   delete `ProgressBar` + import if unused elsewhere (check first).
2. `showWebLoading`: dedupe, stage-map, crossfade, shimmer rebuild,
   escalation timers (20s/60s) via existing `mWebHandler`; remove timers on
   hide/confirm.
3. `onWebPageConfirmed`: fade-out exit, then GONE; cancel animators.
4. Black unification: overlay/overlay-parent/WebView/window/status/nav.
5. Fonts: subset statics + OFL.txt into `assets/fonts/`, build additions +
   whitelist + gates (§7), `createFromAsset` with fallback + static cache.
6. Rename: manifest label literal "OpenCode" + source placeholder + run.sh
   strings + badging gate.
7. Installer recolor in `run.sh` (palette constants only).
8. Verify: 320dp width, fontScale 1.3, landscape, reduced-motion
   (animator scale 0), slow-server sim (error state at 60s), re-pair cycle
   (overlay re-entry), renderer death, rotation during loading, cold start
   flash check, screenshot vs §2 spec. Gates: entry diff shows only
   whitelisted additions; R-id cross-check still 0 mismatches.

## 10. Explicitly not doing

- No bundled Claude/Styrene/Tiempos/Anthropic fonts (proprietary).
- No WOFF2, no variable-font runtime settings, no new XML layouts/drawables,
  no aapt2 re-link, no arsc style edits.
- No fake percentage, no animated dot-count, no Material spinner, no violet.
- No mechanism changes: poll loop, pair flow, DOM verification, retry
  backoff, installer stages all stay exactly as they work today.
