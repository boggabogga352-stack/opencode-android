# 07 — Rename "OpenCode CLI" → "OpenCode" + v2.6.0 build pipeline audit

Scope: read-only audit of `build_v222.py`, `verify_apk.py`, `tests/test_v222_gates.py`,
source tree, and the shipped `dist/OpenCode-CLI-v2.5.0-arm64.apk`
(sha256 `a89bb054…888e1`, 37,919,421 B) via `aapt2 dump badging/xmltree/resources`
(build-tools 36.0.0) + in-memory simulation of the proposed arsc patch using
`build_v222.py`'s own parsers. No code was edited.

## TL;DR for the integrator

1. **Do NOT touch the manifest label, do NOT relink resources, do NOT change the
   package.** The label is a resource reference; rename by patching the *string
   value* inside `resources.arsc`'s global string pool, in place, same slot,
   shorter string. Simulated and verified in memory: **3 bytes** for the app
   name alone, **21 bytes** for name + Settings title + shared-user label.
   Zero resource IDs move, arsc size unchanged, pool count/order unchanged.
2. Version bump is a 2-constant change in `build_v222.py` (base is still the
   v2.1.0 APK, so OLD stays 2100/"2.1.0") plus the hardcoded badging gate,
   default output name, `run.sh APP_VERSION`, and `build.gradle` (source of
   truth only — surgical build reads only signing passwords from it).
3. `verify_apk.py`'s "arsc may differ by ≤4 bytes vs base" gate **will fail**
   the rename (21 rename bytes + 2 icon bytes = 23). Replace the byte-count
   allowance with a semantic whitelist (exact pool indices + icon u32), do not
   just raise the number.
4. Deliverable: `OpenCode-v2.6.0-arm64.apk` (+ `OpenCode-source-v2.6.0.zip`).
   Package stays `com.termux`, cert stays identical → install-over, data kept.
   Launcher/Settings will show "OpenCode"; the home-screen shortcut may need
   re-adding by the user (launcher caches label/icon per shortcut) — note it
   in release notes, nothing to fix in code.

---

## 1. How label / versionCode / versionName are set today

### 1.1 Label: resource reference, not a manifest literal (proven on v2.5.0 APK)

`aapt2 dump xmltree --file AndroidManifest.xml dist/OpenCode-CLI-v2.5.0-arm64.apk`:

```
E: manifest
  A: android:sharedUserId="com.termux"
  A: android:versionCode=2500
  A: android:versionName="2.5.0"
  A: android:sharedUserLabel=@0x7f110113
  A: package="com.termux"
  E: application
    A: android:label=@0x7f11003a
    A: android:icon=@0x7f0e0000
    A: android:name="com.termux.app.TermuxApplication"
    A: android:debuggable=false
    A: android:usesCleartextTraffic=true
    E: activity (TermuxActivity, MAIN/LAUNCHER + LEANBACK_LAUNCHER)
      A: android:label=@0x7f11003a
    E: activity (HelpActivity)      A: android:label=@0x7f11003a
    E: activity (SettingsActivity)  A: android:label=@0x7f11013f
```

`aapt2 dump badging`: `application-label:'OpenCode CLI'` (and every locale
variant, all `'OpenCode CLI'`), `launchable-activity: name='com.termux.app.TermuxActivity' label='OpenCode CLI'`.

`aapt2 dump resources`:
- `0x7f11003a string/application_name` → `() "OpenCode CLI"` — **only the
  default config exists**; there are no localized variants. The per-locale
  badging lines all fall back to this one value. One patch renames all locales.
- `0x7f110113 string/shared_user_label` → `() "OpenCode CLI user"`
- `0x7f11013f string/title_activity_termux_settings` → `"OpenCode CLI Settings"`

Source of truth in the tree (not used by the surgical build, but keep in sync):
`termux-app/app/src/main/res/values/strings.xml:5`
`<!ENTITY TERMUX_APP_NAME "OpenCode CLI">`, used by `application_name` (:16),
`shared_user_label` (:17), permission label/description (:22-23), bootstrap
errors (:31-39), display-over-apps error (:107-109),
`title_activity_termux_settings` (:139), `termux_preferences_title` (:142),
`termux_preferences_summary` (:143). Manifest source:
`AndroidManifest.xml:6,45,57,95` (`@string/shared_user_label`,
`@string/application_name` ×3). Also `build.gradle:56`
`manifestPlaceholders.TERMUX_APP_NAME = "OpenCode CLI"`.

### 1.2 versionCode / versionName / debuggable / cleartext: binary AXML patch

`build_v222.py:101-102`:
```python
VERSION_CODE_OLD, VERSION_CODE_NEW = 2100, 2500
VERSION_NAME_OLD, VERSION_NAME_NEW = "2.1.0", "2.5.0"
```
`patch_manifest()` parses the **base v2.1.0 APK's** binary manifest
(`parse_axml_attrs`), asserts old values exactly (versionCode int 2100,
versionName pool string `"2.1.0"` referenced *only* by versionName,
debuggable bool true), then patches in place: versionCode u32 → 2500,
debuggable → 0, versionName pool bytes overwritten same-length
(`len(NEW)==len(OLD)` asserted — `"2.6.0"` satisfies this). Then
`ensure_cleartext_traffic()` rebuilds the manifest string pool/resource map
to add `usesCleartextTraffic=true` (0x010104ec), remapping shifted pool
indices, with a self-verify that every pre-existing attribute survived.
Manifest grows 17,156 → 17,228 B. Re-parses and asserts all four values.

**Key consequence:** OLD constants describe the *base* (v2.1.0), never the
previous release. For v2.6.0: `VERSION_CODE_NEW=2600`,
`VERSION_NAME_NEW="2.6.0"`, OLD unchanged. Anyone "updating OLD to 2500"
breaks the build (assert fires — fail-closed, good).

### 1.3 What the surgical build takes from where (reproducibility map)

Base: `~/workspace/your_files/OpenCode-CLI-v2.1.0-arm64.apk`, pinned
`BASE_SHA256=647da6a8…6729` (mismatch = hard refusal if it's the default path).
Every entry copied byte-for-byte, original order + compression type, except:

| Entry | Source | Notes |
|---|---|---|
| `classes7.dex` | `--classes7 PATH`; **default: extracted from v2.2.1 APK** (`DEFAULT_ICON_APK`) | ⚠️ stale-default trap, see §5 |
| `classes8.dex` | only with `--classes8 PATH` (e.g. `dist/classes8-touch.dex`) | pre-assembly dup/R-subset/inlined-0x7f checks; whitelists entry + passes `--allow-classes8` to gates |
| `assets/opencode/run.sh`, `inside.sh` | source tree `termux-app/app/src/main/assets/opencode/` (or `--run-sh/--inside-sh`) | `bash -n` checked; warns if `APP_VERSION != VERSION_NAME_NEW` |
| `AndroidManifest.xml` | base, patched (§1.2) | |
| `resources.arsc` | base, 1 u32 repointed (`patch_arsc_icon`: `drawable/ic_foreground` 0x7f070095 file-path pool index → `res/mipmap-xxxhdpi-v4/ic_launcher.png`; asserts mipmap ids 0x7f0e0000/1) | actual diff vs base = **2 bytes** (measured) |
| 10 mipmap PNGs | source tree `res/mipmap-*/` (dims must exactly match base) or `--icon-apk` | `--no-icons` skips arsc+adaptive+mipmaps entirely |
| 2 adaptive-icon XMLs | base, `monochrome`→`foreground` same-length rename | refs asserted first |
| `META-INF/*` | old CERT.* dropped; apksigner writes ALIAS.* | whitelist in `ALLOWED_CHANGED/ADDED/REMOVED` |

Then: assemble → `zipalign -f -p 4` (+ `-c` check) → `apksigner sign`
v1+v2+v3, keystore `termux-app/app/testkey_untrusted.jks`, alias `alias`,
passwords parsed from `build.gradle` at runtime, passed via env only, never
printed. `.idsig` sidecar deleted. Intermediates in a temp dir under `dist/`
(never `/tmp`).

Self-verify (exit 1 if any gate fails, APK left for inspection; exit 2 =
build error): `tests/test_v222_gates.py --expect-version <NEW> --baseline <base>`
(+`--strict-assets`/`--allow-classes8` passthrough), `verify_apk.py <apk> <NEW>
--base <base>` with R-id cross-check `match>0 mismatch=0`, apksigner verify
v1+v2+v3 + cert SHA-256 == base cert, aapt2 badging version + not debuggable,
entry diff ⊆ whitelist, compression + relative order preserved.

**Never** aapt2-relink resources: v2.2.0/v2.2.1 shifted every arsc ID while
dex R classes kept v2.1.0 IDs (14,309 mismatches, app won't open). The rename
below is designed to be the opposite: no ID, offset, count, or size changes.

---

## 2. The rename: exact mechanism (safest = in-place arsc pool truncation)

### 2.1 Where the string lives (measured on v2.5.0 APK = base arsc + 2 icon bytes)

`resources.arsc` (1,191,264 B, STORED) global string pool: chunk at offset 12,
8,461 strings, **UTF-8** (flags 0x100), **not sorted** (no SORTED flag),
**styleCount 0** (no spans to fix). String resource values are u32 indices
into this pool (`_arsc_entries`: value type 0x03, data = pool index).

| Pool idx | Value | Referenced by (entry → id) |
|---|---|---|
| 95 | `OpenCode CLI` | `string/application_name` 0x7f11003a **and** `string/termux_preferences_title` 0x7f110128 (aapt2 dedup — one patch renames both, which is desired) |
| 96 | `OpenCode CLI Settings` | `string/title_activity_termux_settings` 0x7f11013f |
| 100 | `OpenCode CLI user` | `string/shared_user_label` 0x7f110113 |
| 97, 98, 99, 101 | `OpenCode CLI can only…`, `…cannot be installed…`, `…requires "Display over other apps"…`, `…was unable to install…` | bootstrap / permission error dialogs |
| 105 | `Preferences for OpenCode CLI app` | `termux_preferences_summary` |
| 121 / 204 | `Run commands in OpenCode CLI environment` / `execute arbitrary commands within OpenCode CLI environment…` | RUN_COMMAND permission label/description (shown in system permission UI) |

There is **no** existing pool string exactly `"OpenCode"`, so the icon-style
trick (repoint entry u32 at an existing pool string) is impossible for the
label. Options ranked:

1. **✅ In-place shorten the pool string in its own slot (recommended).**
   UTF-8 pool entry = `[charLen][byteLen][bytes][0x00]`, next string found via
   its own offset in the offset table — so a shorter value + new length bytes
   + NUL leaves dead bytes after the terminator that nothing reads. Pool
   count, order, offsets, chunk size, every resource ID: unchanged.
2. ❌ Manifest literal label (change `android:label` type 0x01→0x03 pointing
   at a new manifest-pool string "OpenCode", ×3 attrs): launcher would rename
   but `R.string.application_name` consumers (DocumentsProvider root title,
   preferences title, anything calling `getString(application_name)`) and
   sharedUserLabel/Settings title would still say "OpenCode CLI". Incomplete
   and touches more manifest machinery for less result.
3. ❌ Rebuild the arsc global pool with the new string: same count/order is
   possible in principle, but it rewrites offsets for all 8,461 strings —
   exactly the class of change that caused v2.2.1 if done wrong, for zero
   benefit over option 1. Reject.
4. ❌ Edit `strings.xml` + Gradle/aapt2 rebuild: relink = ID shift = dead app.
   (Still edit `strings.xml`/`build.gradle` as source-of-truth sync, §4 —
   just never ship a relinked arsc.)

### 2.2 Exact patch (simulated in memory against the real v2.5.0 arsc)

Pool[95] data at arsc offset 39431, length bytes at 39429-39430 = `0x0c 0x0c`,
bytes `OpenCode CLI\0`. `"OpenCode"` is a prefix, so the minimal patch is
**3 bytes**: `39429: 0x0c→0x08`, `39430: 0x0c→0x08`, `39439: ' '→0x00`
(leftover `CLI\0` after the terminator is unreachable).

Recommended full set (name + Settings + shared-user), same in-slot method
(rewrite bytes + lengths + NUL, tail left as-is):

| Pool | Old → New | Len bytes |
|---|---|---|
| 95 | `OpenCode CLI` → `OpenCode` | 12→8 |
| 96 | `OpenCode CLI Settings` → `OpenCode Settings` | 21→17 |
| 100 | `OpenCode CLI user` → `OpenCode user` | 17→13 |

Simulated result: **21 bytes differ** vs v2.5.0 arsc
(offsets 39429-39430, 39439, 39444-39445, 39455-39463, 40060-40061,
40071-40075); re-parse yields exactly the three new strings, pool count still
8,461, all 3,026 entry IDs identical, `application_name` resolves to
`"OpenCode"`. Arsc size unchanged.

Optional tier 2 (same mechanism, user-visible sentences): pool 97/98/99/101/
105/121/204 — delete `" CLI"` (4 chars; 8 where it occurs twice in 97/98).
Lengths 180/218/179/58/32/40/75: the three >127 use 2-byte length encoding
(`0x80|hi, lo` ×2); shortened values stay >127, so encoding width is
unchanged — but the patcher must implement the general UTF-8 length encoding
(`build_v222._encode_pool_string` already does), not assume 1-byte lengths.
Preserve `%1$s` and literal `\n` sequences byte-exactly. Recommend doing
tier 2 as well — otherwise error dialogs and the RUN_COMMAND permission
screen keep saying "OpenCode CLI" — but it is separable: ship tier 1 alone if
review wants minimal diff. Either way the gate in §3 must whitelist exactly
the pool indices patched.

### 2.3 Integrator implementation spec (new function in build_v222.py)

Add `patch_arsc_rename(data)` next to `patch_arsc_icon`, applied to the same
base arsc bytes (compose: `patch_arsc_rename(patch_arsc_icon(base_arsc))` or
one function doing both; keep `--no-icons` semantics: rename must apply even
with `--no-icons`, so do not nest it inside the icon branch — currently
`resources.arsc` replacement only happens `if not args.no_icons`; restructure
so arsc is always replaced, icon repoint conditional inside).

Fail-closed assertions (mirror `patch_arsc_icon` style):
- global pool is UTF-8, styleCount 0; locate strings **by value + referencing
  entry**, not by hardcoded index/offset: assert
  `entries[("string","application_name")] == (0x7f11003a, [(0x03, idx, _)])`
  and `pool[idx] == "OpenCode CLI"`; same for `title_activity_termux_settings`
  0x7f11013f / `"OpenCode CLI Settings"` and `shared_user_label` 0x7f110113 /
  `"OpenCode CLI user"`. (Indices 95/96/100 are facts about this base, assert
  them as a cross-check but derive from entries.)
- assert the full reference set of pool[95] is exactly
  `{application_name, termux_preferences_title}` — if a future base dedups
  differently, stop and re-audit rather than silently renaming something else.
- new value strictly shorter, ASCII; write length prefix(es) via the UTF-8
  encoding rules, new bytes, NUL; do not touch tail bytes, offsets, or chunk
  headers.
- re-parse after patch: pool values at those indices == new strings, pool
  count unchanged, `_arsc_entries` IDs identical to before, arsc length
  unchanged, diff byte count == expected (21 for tier 1; recompute/assert
  per tier). Print offsets + byte count like `patch_arsc_icon` does.
- `ALLOWED_CHANGED` already contains `resources.arsc` — no whitelist change
  needed in build_v222.py. Update its comment (currently "exactly one u32").

### 2.4 Proof method (run on the built v2.6.0 APK, all must hold)

```bash
BT=toolchain/android-sdk/build-tools/36.0.0
APK=dist/OpenCode-v2.6.0-arm64.apk
$BT/aapt2 dump badging $APK | grep -E "^(package|application:|launchable|application-label:)"
# package: name='com.termux' versionCode='2600' versionName='2.6.0' …
# application: label='OpenCode' …   launchable-activity: … label='OpenCode'
# application-label:'OpenCode'  (and every application-label-<locale>:'OpenCode')
$BT/aapt2 dump xmltree --file AndroidManifest.xml $APK | grep -E "label\(|versionCode|versionName|sharedUser"
# label refs UNCHANGED: @0x7f11003a (application + TermuxActivity + HelpActivity),
# @0x7f11013f (Settings), sharedUserLabel=@0x7f110113, versionCode=2600, versionName="2.6.0"
$BT/aapt2 dump resources $APK | grep -A1 -E "0x7f11003a|0x7f110113|0x7f11013f"
# application_name "OpenCode" / shared_user_label "OpenCode user" / …Settings "OpenCode Settings"
python3 verify_apk.py $APK 2.6.0 --base ~/workspace/your_files/OpenCode-CLI-v2.1.0-arm64.apk --allow-classes8
# R scalar fields checked: match=<same as v2.5.0 run> mismatch=0 ; RESULT: PASS
python3 tests/test_v222_gates.py $APK --baseline ~/workspace/your_files/OpenCode-CLI-v2.1.0-arm64.apk \
    --expect-version 2.6.0 --strict-assets --allow-classes8   # exit 0
$BT/apksigner verify --verbose --print-certs $APK   # v1+v2+v3 true, cert == pin b6da0148…ee5e1
```

Plus a byte-diff assertion vs base arsc: same length, diff offsets ⊆
{icon u32 at 687304-687305} ∪ {rename slots} (23 bytes total for tier 1).
That, plus R-id `mismatch=0`, is the proof no ID shifted — the exact
invariant whose violation killed v2.2.1.

---

## 3. Gate changes required (or the build fails / rename is unverified)

1. **`verify_apk.py` arsc-diff gate (blocking):** currently fails if arsc
   differs from baseline by >4 bytes ("only the ≤4 B icon patch is allowed").
   Rename makes it 23 (tier 1) or more (tier 2). Replace with a semantic
   check: parse both arscs; assert same length, same entry ID map, global
   pool same count, pool values differ **only** at the whitelisted indices
   with exactly the expected old→new values, and entry values differ only
   for `drawable/ic_foreground`. Keep a hard byte-diff ceiling as a backstop
   (e.g. ≤64) so a relink (megabytes of diff) still fails loudly. Do not
   simply raise 4→23: a bare number would also bless 23 bytes of ID shift.
2. **`build_v222.py` self-verify badging gate (blocking):** lines ~800-801
   hardcode `versionCode='2500'` / `versionName='2.5.0'` — parameterize from
   `VERSION_CODE_NEW/VERSION_NAME_NEW` so this never drifts again. Add a
   label gate: `"application-label:'OpenCode'" in badging` and
   `"OpenCode CLI" not in badging` (badging contains no other legit
   occurrence). Also update docstring, argparse description/help, default
   `--out`.
3. **`tests/test_v222_gates.py`:** no label check exists today. Add to gate B
   (manifest) or C (arsc): application_name value == `"OpenCode"` (it already
   parses arsc + manifest; needs pool values — check what its parser retains,
   extend minimally), and manifest label ref still `@0x7f11003a`. Keep
   `--expect-version 2.6.0` flowing from build_v222 (already parameterized).
4. `verify_apk.py` docstring/`EXPECT_CERT_SHA256` unchanged. Its
   `APP_VERSION == versionName` check will enforce the run.sh bump (§4).

## 4. Every place the name appears: change vs keep

### Change (user-visible identity)
- **arsc pool 95/96/100** (+ tier-2 sentences) — §2. Covers: launcher icon
  label, app drawer, Settings → Apps, recents/task label, HelpActivity,
  SettingsActivity title, preferences title, DocumentsProvider (SAF) root
  title (`TermuxDocumentsProvider.java:68` `getString(R.string.application_name)`),
  shared-user label, RUN_COMMAND permission label (tier 2).
- **Source-of-truth sync** (no effect on surgical build, prevents future
  Gradle build from resurrecting the old name): `strings.xml:5` entity →
  `"OpenCode"` (one line renames all derived strings incl. tier-2 sentences),
  `build.gradle:56` manifestPlaceholder → `"OpenCode"`, `build.gradle:47-48`
  versionCode 2600 / versionName "2.6.0".
- **`run.sh:40`** `APP_VERSION="2.6.0"` (gate-enforced).
  `run.sh:2643` user instruction `Settings > Apps > OpenCode CLI > Battery`
  → `OpenCode` (must match what user sees in Settings after rename).
- **README.md / MASTER.md**: new v2.6.0 section titled "OpenCode"; leave
  historical v2.2.x sections untouched (they're a changelog, not identity).

### Keep exactly as-is (compatibility / not identity)
- **Package `com.termux`**, `sharedUserId=com.termux`, all component class
  names (`com.termux.app.TermuxActivity`, …), permission names
  (`com.termux.permission.RUN_COMMAND`, `com.termux.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION`),
  shortcut targetPackage/targetClass (`res/xml/shortcuts.xml` — labels there
  are `@string/action_*`, no app name; nothing to change).
- **Signing cert / keystore / alias** — install-over depends on it.
- **Internal paths & commands:** `~/.opencode-apk` (62 refs in run.sh),
  `/sdcard/.opencode-cli` vault, `~/opencodefiles`, `oc`, `opencode-*`
  commands (opencode-snapshot/-repair/-status/…), state/config filenames.
  Renaming any of these orphans existing installs' data. The user asked to
  rename the app, not migrate its data.
- **"Official OpenCode CLI"** strings referring to the upstream tool, not the
  app: `run.sh:1754` menu label `"Official OpenCode CLI (latest)"` (gate F in
  test_v222_gates.py and run_tests.py assert this exact string — changing it
  breaks gates and is semantically wrong), `OpenCodeSetup.java:34` comment.
- **git identity** `user.name "OpenCode CLI"` (`run.sh:2865`, `inside.sh:1561`):
  cosmetic commit author for auto-commits. Changing is safe but rewrites
  nothing retroactively and splits author history; recommend keep, or change
  only if Arsham wants commits authored "OpenCode". Flag, don't silently flip.
- Code comments (`TermuxActivity.java:739`, `TermuxService.java:145`,
  `OpenCodeSetup.java:27`, `run.sh:345`): harmless either way; update
  opportunistically in files already being edited, don't churn dex for comments.
- Historical deliverables/audits/backups (`dist/OpenCode-CLI-v*.apk`,
  `audits-v222/`, `backups-*/`): keep names — they're the rollback chain and
  `DEFAULT_BASE`/`DEFAULT_ICON_APK` point into `your_files/` by exact name.

### Known non-rename: notification title says "Termux" today
`TermuxService.java:322` `.setContentTitle(TermuxConstants.TERMUX_APP_NAME)`
and channel name `TERMUX_APP_NAME + " App"` — but
`TermuxConstants.java:350` is `TERMUX_APP_NAME = "Termux"` (never rebranded;
constant is compile-time inlined: classes7.dex contains `Termux App` /
`Termux`, zero `OpenCode CLI`). So the foreground-service notification
currently titles itself "Termux", independent of the launcher label. The
arsc rename does **not** affect it. If v2.6.0 wants the notification to say
"OpenCode", that's a classes7 change: in the recompiled TermuxService (or
wherever the integrator owns it) use the literal `"OpenCode"` / channel
`"OpenCode App"` instead of the inlined constant — do **not** edit
`TermuxConstants.java` and expect effect: it's in classes2.dex (base dex,
not replaced), and the constant is inlined into callers anyway. Note:
changing the notification *channel name* is cosmetic; changing channel *ID*
would reset user notification settings — keep ID. Wake/wifi lock tags
(`TermuxService.java:467,481`, `termux:service-wakelock` / `termux`) are
internal identifiers — keep.

## 5. Build reproducibility risks for the v2.6.0 integrator

1. **Stale classes7 default:** without `--classes7`, build_v222 extracts
   classes7.dex from the **v2.2.1** APK — silently shipping ancient Java.
   v2.5.0's classes7 is `dist/classes7-v222.dex` (145,372 B, rebuilt per
   release despite the name). Integrator must pass the new dex explicitly:
   `--classes7 <new>` and `--classes8 dist/classes8-touch.dex` (or its
   successor if touch work merged into classes7 — then omit `--classes8`
   and the gates correctly forbid classes8 diff; decide based on where the
   v2.6 Java work lands, and state it in the release notes).
2. **Base/icon defaults point at `~/workspace/your_files/`**, not `dist/`:
   base v2.1.0 (hash-pinned, good), icon-apk v2.2.1 (only used for classes7
   default + `--icon-apk` mipmaps). Keep those files; don't rename
   historical deliverables.
3. **`--strict-assets`** should be on for release (assets == source tree);
   README's canonical command includes it. Without it, a stale run.sh ships
   silently except the APP_VERSION warning.
4. Signing passwords come from `build.gradle` — if integrator edits that file
   for version/name sync, do not disturb `signingConfigs` lines;
   `read_signing_passwords()` regex-grabs `storePassword`/`keyPassword` and
   fails closed if absent.
5. Exit codes: 0 = built+gates pass, 1 = built but gate failed (APK left in
   place — do not ship), 2 = build error. Ship only on 0.
6. Deliverable naming: `dist/OpenCode-v2.6.0-arm64.apk` →
   copy to `~/workspace/your_files/OpenCode-v2.6.0-arm64.apk`, source zip
   `OpenCode-source-v2.6.0.zip` (previous pattern:
   `OpenCode-CLI-source-vX.Y.Z.zip`). Dropping `-CLI` from filenames matches
   the rename; nothing in the build references the output filename except
   the default `--out` (update it) — but keep `--out` explicit in the
   release command anyway.

## 6. Exact integrator checklist (v2.6.0 rename + version)

1. `build_v222.py`: `VERSION_CODE_NEW=2600`, `VERSION_NAME_NEW="2.6.0"`
   (OLD stays 2100/"2.1.0"); parameterize badging gate + add label gate;
   default `--out dist/OpenCode-v2.6.0-arm64.apk`; docstring/help updated;
   add `patch_arsc_rename()` per §2.3 (tier 1 minimum, tier 2 recommended),
   composed with icon patch, active even under `--no-icons`;
   `ALLOWED_CHANGED` comment updated.
2. `verify_apk.py`: semantic arsc whitelist gate per §3.1 (pool indices +
   expected values + icon u32 + byte ceiling backstop).
3. `tests/test_v222_gates.py`: label assertions per §3.3.
4. Source sync: `strings.xml:5` entity, `build.gradle:47-48,56`,
   `run.sh:40` APP_VERSION, `run.sh:2643` Settings path text. Nothing in §4
   "keep" list touched.
5. Build: `python3 build_v222.py --classes7 <new classes7> --classes8 dist/classes8-touch.dex --strict-assets --out dist/OpenCode-v2.6.0-arm64.apk`
   → must exit 0.
6. Proof: run §2.4 commands; badging label `OpenCode` in all locales,
   versionCode 2600/versionName 2.6.0, label refs unchanged, R mismatch=0,
   cert pin match, arsc diff = 23 bytes (tier 1) at whitelisted offsets.
7. Copy deliverables to `your_files/` with new names; README v2.6.0 section
   noting: app renamed to OpenCode (same package/data, install-over),
   home-screen shortcut may need re-adding to pick up new label.
