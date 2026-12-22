# 04 — Installer UI/UX audit (v2.6.0)

Scope: `run.sh` (3,779 lines, host dashboard) + `inside.sh` (2,607 lines, guest UI),
plus the handoff into the Java WebView loading overlay (`TermuxActivity.java:1520-1565,1786-1806`)
for continuity only. Read-only audit; no code changed.

User ask: installer + loading screen "more modern, shouldn't feel vibe coded",
full black Vercel theme, smooth, no glitches. Hard constraint honored throughout:
**download chains, mirrors, vault, resume, background daemon, stage order/targets,
state file format, `@@PROGRESS` protocol — all untouched.** Every proposal below is
presentation-layer or a display-only mapping.

## Verdict

The v2.3.0 design system is real but only half-applied. There are effectively
**three** visual languages on screen during one install:

1. The dashboard (`run.sh:772-811`): violet `#A78BFA` on whatever the terminal
   default background is (nothing sets pure black), dim `#71717A`.
2. The card/row system (`run.sh:623-702`): same violet but dim `#8C8C98`,
   text `#EBEBF0` — different greys from the dashboard.
3. Legacy raw output: `C_RED/C_YEL/C_GRN` basic ANSI (`run.sh:604`), `==>` echoes,
   `ERROR:`/`WARNING:` bare lines, and the Java overlay (`#0C0C0C` bg, `#EEEEEE`
   text, `#8E8E93` sub, stock Android spinner, no violet at all).

That inconsistency — not any single screen — is what reads as "vibe coded".
Fix = one palette, one type/spacing scale, one bar, one spinner, honest progress,
fixed-height frames. Details below, ordered by severity.

---

## P0 — Glitches the user can see

### 1. Alt-screen is entered, then immediately left, and never re-entered
`first_install_ui` (`run.sh:1936-1950`): `ui_header` → `ui_enter` (alt buffer
`\033[?1049h`, hide cursor, INT/TERM trap, `run.sh:813-818`), then
`ui_done_cursor` = `ui_leave` (`run.sh:1942,839`) so the storage prompt can show.
After `ensure_storage`, only `\033[?25l` (hide cursor) is re-emitted (`run.sh:1946`).
Consequences for the entire install:
- Dashboard redraws with `\033[H\033[J` on the **normal** buffer: every frame
  erases from home to end-of-screen, wiping scrollback content above it and
  making any line printed by anything else vanish/flicker.
- The INT/TERM trap installed by `ui_enter` was cleared by `ui_leave`
  (`run.sh:828`), so Ctrl+C during the viewer loop no longer prints
  "Screen closed. Setup continues…" and can leave the cursor hidden
  (only the EXIT trap at `run.sh:487` saves it).
- `ui_success_screen`/`failed` paths call `ui_leave` again — harmless but shows
  the state machine is muddled (`UI_ALT` is 0 while a fullscreen UI is running).

Fix (presentation only): after `ensure_storage`, call `ui_enter` again (re-arm
alt buffer + trap) instead of the bare `\033[?25l` at `run.sh:1946`. Keep the
storage step on the normal buffer exactly as now. This one line removes most
"glitchy redraw" perception.

### 2. Dashboard ignores NO_COLOR / UI_ENABLED / non-tty
`ui_header` gates only the alt-screen (`run.sh:833`). `ui_dashboard` (`772-811`)
and `ui_gradient_bar` (`751-764`) hardcode truecolor escapes (`167;139;250`,
`113;113;122`, `63;63;70`) and legacy `C_RED`/`C_B` (`604`) unconditionally.
With `NO_COLOR=1`, `UI_ENABLED=0`, or output redirected, the dashboard still
emits full color + `\033[H\033[J` + synchronized-output sequences into the
terminal/log. The card system (`ui_color`, `run.sh:623`) does this correctly;
the dashboard bypasses it.
Fix: dashboard/bar/success screen must consume the same `UI_*` variables
(empty when color is off) and, when color is off, print a plain line-oriented
status (stage change only), not a repainting frame.

### 3. `UI_REDUCED_MOTION` is parsed, stored, documented — and never read
Config key exists (`run.sh:351,366,388,415,2987,3033`); zero consumers in
either script. Spinner, easing, and 4 fps repaint run regardless.
Fix: wire it (see §Design system → Motion). Also honor `NO_COLOR` ⇒ no shimmer.

### 4. Fake percent + fake ETA (the biggest trust killer)
Stage targets are fixed constants (`run.sh:1843-1853`: 25/50/70/88/93/100).
The viewer eases `UI_PCT10` toward `target-2%` with `step=(gap/14)+1` every
0.25 s (`run.sh:2146-2150`, same in `run_ui:942-946`), i.e. it reaches ~48%
within seconds of the Debian stage starting, then sits there for minutes.
ETA is then derived from that invented number:
`eta = elapsed*(1000-pct10)/pct10` (`run.sh:779-784`), shown from 2% onward.
Early it promises absurdly short times; during a long stage it counts *up*.
Meanwhile real data exists and is already parsed: `@@PROGRESS done/total MB`
+ speed (`run.sh:869-906`) — but it only feeds a side line, not the bar.
Fix (display math only, targets/state untouched):
- Within a stage, interpolate the bar across that stage's band
  `[prev_target, target]` using `done/total` when `total>0`; when total is
  unknown, hold at band start + slow indeterminate pulse on the bar track,
  never creep to band end.
- Drop global ETA. Show ETA only for the current download:
  `(total-done)/speed` when speed > 0, else omit. Elapsed stays.
- Never let displayed % decrease (monotonic clamp), including across resume
  where `UI_PCT10` restarts at 0 while daemon is at e.g. 70% — currently the
  bar visibly rewinds and re-eases on every reopen (`run.sh:832,2146`).
  Seed `UI_PCT10` from `IS_PCT` band start on first fresh state read.

### 5. Raw log / apt text leaks onto the dashboard substatus
`ui_substatus` (`run.sh:851-862`) greps `install.log` for keywords including
`Get:`, `Hit:`, `Setting up`, `Unpacking`, `%`, `Need to get` and prints the
raw line (clipped to a hardcoded 64 chars at `run.sh:804-805`). So the
"modern" dashboard regularly shows lines like
`Get:12 http://deb.debian.org/debian bookworm/main arm64 …` or
`Setting up libc6:arm64 (2.36-9+deb12u…)`. This is the single most
"vibe coded" surface. The keyword list also matches almost anything with `%`.
Fix: map to a closed vocabulary of human phases, never echo log text:
`Downloading packages`, `Installing packages`, `Updating package lists`,
`Trying another mirror`, `Saving checkpoint`, `Checkpoint saved`.
Derive from the same grep (mechanism unchanged), display only the mapped label.
Mirror hostnames may be shown (they're meaningful) but as `Mirror · deb.debian.org`,
truncated to width — see §6.

### 6. Narrow-terminal clipping/wrapping (phone portrait)
- `run.sh ui_width` (`606-613`): floors at **40** even if the terminal is
  narrower (small font off / split screen / foldable cover ≈ 32-38 cols),
  caps at 74. Every width computation then overflows → wrap → dashboard
  height changes → jumpy redraw.
- Dashboard lines are **not truncated at all**: stage rows (`790-797`),
  substatus (`%.64s`, `804`), progress line (`808`), footer
  "Safe to close the app — setup continues in background." (55 chars, `810`)
  all wrap on a 40-48 col phone terminal. Variable frame height + `\033[J`
  = visible flicker/layout shift 4×/s.
- `inside.sh` has **no truncation anywhere**: `ui_header/ui_row/ui_kv/ui_hint/
  ui_error_card` (`220-246`) print raw; long call sites wrap mid-phrase
  (e.g. `inside.sh:892,902,1145,1157`). `ui_kv` label column is 14
  (`inside.sh:238`) vs 17 in run.sh (`647`) — same component, different grid.
- `ui_trunc` (`run.sh:633-637`) measures `${#t}` (characters, locale-dependent;
  byte count under C locale) and subtracts a magic 4; wide glyphs (`◆ ✓ ⠋ ↓ …`)
  are assumed width 1, which is font-dependent in Termux.
Fix: floor = actual width (min 32), every dashboard/card line passes through
one `ui_clip` that guarantees ≤ width-2 visible columns; fixed frame height
(reserve substatus/progress lines even when empty); unify kv column at 16.

### 7. Failure screen dumps raw logs, unstyled, four copies of the code
`show_failure_tail` (`run.sh:908-918`) prints 8 grep'd error lines + 15 tail
lines, no truncation, no color, no structure — URLs, dpkg paths and all.
The surrounding error block is copy-pasted at `run.sh:960-968` (run_ui),
`1980-1985`, `2112-2118`, plus variants `2030-2073,2126-2139`.
Fix: one `ui_failure_card <stage> <exit> <logfile>` used by all sites:
red ✗ + human stage name, one-line cause (first mapped error, clipped),
"Your progress is saved — reopen to resume", dim footer with log path.
Raw tail only behind `opencode-logs` (already exists, `ui_pretty_log:703`).
Keep the grep; change only what's printed.

---

## P1 — Inconsistency / polish

### 8. Three bars, three spinners, two dim greys
- Bars: dashboard `ui_gradient_bar` (fractional 1/8 cells, but **no gradient
  and no shimmer** despite the comment at `run.sh:749-750` — solid violet +
  `#3F3F46` track); card `ui_bar` (`663-674`, toggles color per cell, dim
  `#8C8C98` track, different width math `width-14`); inside `ui_bar`
  (`247-258`, `width-22`, dim `#71717A`). Same user, three bars.
- Spinners: braille 10-frame everywhere (good) but cadence differs —
  dashboard 0.25 s/frame (`run.sh:2155`), `ui_spinner_run` 0.12 s (`687`),
  inside progress watcher emits every 3 s (`inside.sh:460-487`, `tick%3`)
  so its spinner visibly jumps/skips. Inside `ui_row run` uses a static `⠋`
  (`inside.sh:231`) that never animates.
- Greys: dim is `#8C8C98` (cards), `#71717A` (dashboard + inside),
  `#8E8E93` (Java overlay). Text `#EBEBF0` vs default terminal fg (dashboard
  stage names print with **no color at all**, `run.sh:793`) vs `#EEEEEE` (Java).
- Legacy palette `C_GRN/C_CYN/C_YEL/C_RED` basic ANSI (`run.sh:604`) still used
  by `ensure_storage` (`992-1005`) and failure lines — visibly different green/
  yellow from the truecolor semantic colors.
- `banner()` (`run.sh:539-547`) hardcodes its own escapes and ignores
  `UI_ENABLED`; title says "OpenCode Web" while dashboard header, `ui_title`
  ("OpenCode · …", `638-644`), inside header ("OpenCode Web", `inside.sh:2110`)
  and success screen all phrase the brand differently.

### 9. Stage naming is implementation-speak
Dashboard stages (`run.sh:1938-1940`): "Storage + hidden vault",
"Termux packages", "Debian Linux download", "Linux tools",
"Official OpenCode Web (latest)" (30 chars — wraps with spinner+time on
narrow screens), "Project ~/opencodefiles", "Hidden vault snapshot".
These strings are **keys** (`install_stage_idx_of:1748-1760`, state file,
old-label aliases) — do not rename them. Add a display-label array parallel
to `UI_STAGES` (presentation-only mapping by index):
`Storage`, `Base packages`, `Debian`, `Linux tools`, `OpenCode`,
`Workspace`, `Backup`. Same for failure card + success screen.
Also "step %d/%d" (`run.sh:802`) counts *done* stages, so it reads
"step 0/7" while stage 1 is running — display `active_idx+1`.
Footer copy: two dim lines every frame (`810-811`) is noise; one line,
and only until first stage completes. "Ctrl+C only closes this screen"
is currently also *wrong* (trap cleared, §1).

### 10. Raw echoes outside the dashboard
During first install these go to `install.log` (daemon), but on every later
launch/repair they print straight to screen, unstyled, next to `banner()`:
`run.sh:554` retry, `586` `==> Repairing…`, `2173/2195/2238/2267` `==>` lines,
`2203/2212/2215` apt chatter, `2599/2601` preflight WARNING/ERROR (preflight
runs *before* the dashboard, `run.sh:3657`, so a low-disk user gets bare
`WARNING:` text as the app's first impression), `3673/3678` launch ERRORs,
`50-51` early ERRORs, `481-493` session messages, crash-loop echoes
(`~3755`). Inside.sh is cleaner (4 bare echos) but its `ui_row` text leaks
jargon: mirror URLs (`inside.sh:908,945,951`), "apt mirror OK: … (saved for
future runs)" (`926,948`), cache MB bookkeeping (`567,1061`).
Fix: route through `ui_row/ui_warn/ui_err` (run.sh) with human copy;
keep exact strings in `log()` for support. `==>` prefix: delete everywhere.

### 11. Redraw cost / flicker mechanics
Each 0.25 s frame forks: `stty|awk` (ui_width, called 2-3×/frame via
dashboard+bar), `date` ×2, `tail|tr|grep|tail` (substatus),
`tail|grep` + up to 3 `awk` (progress parse), `seq` in bar. On a phone under
apt load that's jitter — frames land unevenly, spinner stutters.
Synchronized output (`\033[?2026h/l`, `run.sh:788,812`) is correctly used,
but full-screen clear each frame defeats it partially; Termux support for
2026 should be verified on device (if unsupported it's a no-op, fine).
Fix: cache width (recompute on SIGWINCH only), build the whole frame in a
variable and `printf` once, poll log files at 2 Hz but animate spinner/bar
interpolation at ~8-10 Hz from cached data (smooth without fork storms),
only repaint changed lines if trivially possible — fixed-height frame +
single write is enough; don't build a diffing engine in bash.
120 Hz panel is irrelevant here; perceived smoothness = even frame pacing
+ no layout shift, not refresh rate.

### 12. Success → loading continuity break
Sequence today: dashboard 100% → `ui_success_screen` (`841-850`, left-aligned
terminal text, violet ✓) → `sleep 1` (`2108`) → main falls through to
`ensure_termux_packages/ensure_debian` (possible raw echoes, §10) →
`login_debian run` → inside header+kv URL/Bind (`inside.sh:2110-2112`) →
tmux (status bar `#111113`/`#A78BFA`, `inside.sh:1383-1390`) → Java overlay
(`#0C0C0C`, centered, stock spinner, "Pairing automatically…" — the clipped
"Pairi/Conne" in the user's screenshot is this overlay's centered text being
cut, a Java layout issue for the UI subagent, but it proves the handoff is
where polish dies).
Three backgrounds (`terminal default` / `#111113` / `#0C0C0C`), two layouts
(left vs center), violet present then absent. Fix by adopting one token set
(§Design system) across dashboard, tmux status, and Java overlay; success
screen becomes a brief centered-equivalent: same ✓, "Setup complete",
then a single dim line "Starting OpenCode…" that matches the overlay's
first stage text verbatim, so the eye reads one continuous flow.
Remove the inside URL/Bind kv block from the auto-launch path (keep in
`opencode-status`): the user never needs `127.0.0.1:4096` during launch.

### 13. Smaller items
- `ui_spinner_run` (`676-702`): label truncated to 44 fixed, elapsed shown as
  raw seconds in spinner but `ui_fmt_time` in result; non-tty path prints
  nothing until done (long silence in logs/CI) — print start line when plain.
- `ui_title` truncates title to 40 fixed (`642`) regardless of width.
- `ui_err` always appends "Details: opencode-logs" (`661`) even for trivial
  warnings-as-errors; make it opt-in.
- `ui_pretty_log` (`703-738`): level detection by substring (`*OK*` matches
  any word containing OK); timestamps dimmed — fine — but no width-safe
  handling of the `ts` column when absent (alignment shifts).
- Dashboard header shows version `v2.5.0` (`789`) — after rename/version bump
  ensure single source (`APP_VERSION`, `run.sh:44`); subtitle
  "One-time setup · Debian · official OpenCode Web" repeats stage info.
- Inside progress line (`inside.sh:265-279`) is two lines with `\r\033[K`
  + cursor-up clear (`280-283`): if a `ui_row warn` prints mid-progress
  (stall, `503`) the clear erases the wrong lines. Guard: clear before any
  row print in that watcher (already done at stall; audit other paths).
- `progress_emit` label is parsed by `cut -d' ' -f4-` (`run.sh:859`): labels
  containing leading spaces/double spaces break; keep protocol, but trim.
- Elapsed timer includes time app was closed (by design, resume) — label it
  honestly or reset display elapsed per viewing session while keeping
  daemon start for logic. "47m elapsed" after reopening next day looks broken
  (capped by 6 h freshness, `run.sh:2079`, still confusing).

---

## Design system proposal (v2.6.0, presentation only)

### Palette — pure black Vercel/Geist, one token set everywhere
| Token | Hex | Use |
|---|---|---|
| bg | `#000000` | terminal bg (colors.properties / OSC 11), Java overlay, tmux |
| surface | `#0A0A0A` | cards (Java), tmux status bg |
| border/track | `#262626` | bar track, dividers, tmux pane border |
| text | `#EDEDED` | primary |
| secondary | `#A1A1A1` | stage pending, subtitles |
| muted | `#666666` | footer, timestamps, elapsed |
| accent | `#FFFFFF` | active spinner, bar fill, ✓ done (Vercel = white on black) |
| success | `#3ECF8E`→ use `#4ADE80` sparingly | only final ✓ / ok rows |
| warning | `#F5A524` | warn rows |
| error | `#E5484D` | ✗, failure card |
Drop violet `#A78BFA` and cyan entirely (cyan currently only in git-branch
prompt `inside.sh:1429` + unused `UI_CYN`). If brand violet must survive,
confine it to the single `◆` glyph in the header — nowhere else.
Terminal bg: scripts cannot reliably set it; ship `colors.properties`
(background `#000000`, foreground `#EDEDED`, cursor `#FFFFFF`) via the Java/
assets side, and emit OSC 11 `#000000` in `ui_enter` / restore in `ui_leave`
as belt-and-braces. Java overlay: bg `#000000` (was `#0C0C0C`), text
`#EDEDED`, sub `#A1A1A1`, replace stock ProgressBar with the same braille/
dots animation or a thin white indeterminate bar matching the terminal bar.

### Typography (terminal = one monospace; hierarchy by weight/case/space)
- Header: bold `OpenCode` + muted ` · Setup` ; no ◆+version+subtitle stack.
- Stage rows: 2-space indent, glyph column width 2, label, right-aligned
  muted duration. Active = white bold label; done = secondary + ✓ white;
  pending = muted `·`; failed = error ✗.
- Meta line (elapsed · step · download) muted, single line, `·` separators.
- No ALL-CAPS, no `==>`, no `ERROR:` prefixes, sentence case, `…` not `...`
  (fix `run.sh:554,2011,2055` etc.), `—` sparingly.
- Java overlay: Geist-like sans (system sans is fine), 17sp medium title,
  13sp secondary sub, letter-spacing 0 — matches terminal hierarchy.

### Bar / spinner / motion
- One bar component both scripts: width = `ui_width-14`, fill `━` white,
  track `━` `#262626`, fractional 1/8-cell head (keep `ui_gradient_bar`
  mechanics, rename `ui_bar`, delete the other two), percent right-aligned
  tabular (`%3d%%`) so digits don't jitter.
- Spinner: keep braille 10-frame; 80 ms/frame in `ui_spinner_run`,
  dashboard frame tick 100 ms with data poll 250 ms.
- `UI_REDUCED_MOTION=1` or `NO_COLOR`: static `●` active glyph, no easing
  (bar jumps to true value), repaint 1 Hz, no shimmer (there is none — keep
  it that way; shimmer = vibe-coded tell).
- Fixed-height dashboard frame (header 2, stages 7, blank, bar, meta,
  substatus reserved, footer 1) = 15 lines always; single `printf` per frame
  inside `\033[?2026h…l`; no `\033[J` full clear after first paint —
  home + overwrite + clear-to-EOL per line.

### Stage display names (internal labels unchanged)
Storage · Base packages · Debian · Linux tools · OpenCode · Workspace · Backup
Substatus closed vocabulary: Downloading · Installing · Updating package
lists · Trying another mirror · Saving checkpoint · Checkpoint saved ·
Starting background setup · Resuming setup.

---

## Exact function-level change list

run.sh:
1. `ui_width` (606): floor to real width (min 32), cache + SIGWINCH refresh.
2. Palette block (604, 624-632): replace with token table above; delete
   `C_*` legacy; dashboard/bar/success/banner consume `UI_*` only.
3. `ui_trunc`→`ui_clip` (633): guarantee ≤ width-2, used by *every* line
   incl. dashboard rows/footer/substatus/progress.
4. `ui_bar` (663) + `ui_gradient_bar` (751): merge into one; tabular %.
5. `ui_dashboard` (772): fixed height, display labels, step=active+1,
   no fake ETA, download ETA only, one footer line, single-write frame.
6. `ui_substatus` (851): map to closed vocabulary, never raw log text.
7. `ui_progress_parse` (869): also return band fraction for bar (§4);
   monotonic clamp; seed from `IS_PCT` on resume (viewer loop ~2075).
8. Viewer easing (2146-2150) + `run_ui` easing (942-946): interpolate only
   from real fraction; reduced-motion = snap.
9. `first_install_ui` (1946): `ui_enter` after storage instead of bare
   cursor-hide. Display-label array next to `ui_register_stages` (1938).
10. `show_failure_tail` (908) → `ui_failure_card`; replace 4 call sites
    (960, 1980, 2112, +2030/2063/2126 variants share it).
11. `ensure_storage` (992-1005), `retry` (554), `repair_dpkg` (586),
    `apt_progress_emit` (2173), `ensure_termux_packages` echoes
    (2195,2203,2212,2215,2238,2267), `preflight` (2599-2601), launch
    errors (3673,3678): route via `ui_*`, human copy, log keeps detail.
12. `banner` (539): use tokens + `ui_color`; align wording with header.
13. `ui_success_screen` (841): tokens, "Starting OpenCode…" handoff line.
14. `ui_spinner_run` (676): width-aware clip, plain-mode start line,
    reduced-motion static glyph. `ui_title` (638): width-aware, not 40.
15. Wire `UI_REDUCED_MOTION` into 5/8/14 + dashboard tick.

inside.sh:
16. Palette (203-211): same tokens; drop cyan/violet; add `UI_TXT`.
17. `ui_header/ui_row/ui_kv/ui_hint/ui_error_card` (220-246): clip to width,
    kv column 16, row glyph column matches run.sh.
18. `ui_bar` (247): same component/width math as run.sh.
19. `ui_progress_line` (265): single line (spinner+phase+MB+speed), clip;
    watcher emit 1 s (431-487) so spinner doesn't jump (display cadence
    only — stall watchdog timing unchanged: count seconds, not emits).
20. Copy pass: mirror/apt jargon rows (556-591, 775-955, 978-1061) →
    human phase + optional dim mirror host; keep detail in log.
21. `web_serve_watchdog` header/kv (2110-2112): remove from auto-launch
    path (keep for status command); tmux block (1383-1390): bg `#000000`,
    fg `#A1A1A1`, active `#FFFFFF`, border `#262626`.
22. Shell prompt (1431-1432): white `❯`, muted branch (drop cyan/violet).

Java (for UI subagent, continuity tokens): overlay bg `#000000`, text
`#EDEDED/#A1A1A1`, custom thin bar/dots instead of stock spinner, stage
texts aligned with terminal ("Starting OpenCode…", "Pairing…",
"Opening workspace…"), fix centered-text clipping from screenshot.

## Verification (before ship)
- Render frames at COLUMNS = 32/40/48/60/80: no wrap, fixed height, no clip
  of stage names; capture with `script` and diff frame heights.
- `NO_COLOR=1`, `UI_ENABLED=0`, `UI_REDUCED_MOTION=1`, non-tty redirect:
  zero escape bytes in output (grep for `\033`).
- Simulated install (existing e2e sim): bar monotonic, never sits at
  target-2% during long stage, no raw `Get:`/`Setting up` on screen,
  ETA only with real speed, resume mid-stage doesn't rewind bar.
- Ctrl+C during viewer: cursor restored, "setup continues" message, daemon
  unaffected; reopen reattaches (existing behavior preserved).
- Failure injection per stage: one card format, ≤ width, no log dump.
- Success path visual: dashboard → success → overlay same bg/text tokens,
  no raw echoes between.

## Explicitly not changing
Stage order/labels/targets, state file, daemon/viewer freshness logic,
`@@PROGRESS` format, mirror/download/vault/checkpoint mechanisms,
`install.log` content (raw detail stays there for `opencode-logs`),
tmux session behavior, web pair/ready contract.
