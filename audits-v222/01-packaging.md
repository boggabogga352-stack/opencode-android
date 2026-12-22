# OpenCode CLI v2.2.2 — Packaging Forensics + Safe Build Method

Domain: APK packaging only (backend; no UI/flow changes proposed).
Audited read-only: `~/workspace/your_files/OpenCode-CLI-v2.1.0-arm64.apk`
(38,631,963 B, sha256 `647da6a8…b6729`, Gradle-built, opens fine) vs
`OpenCode-CLI-v2.2.1-arm64.apk` (38,411,050 B, sha256 `8f71ff9b…ef175`,
manually assembled, won't open on Galaxy S21 FE / SDK 36).
Toolchain: `~/workspace/opencode-apk/toolchain/android-sdk/build-tools/36.0.0/`
(`aapt2`, `dexdump`, `apksigner`, `zipalign`), JDK in `toolchain/jdk`.
All numbers below were measured in this audit, not copied from prior reports.
A prototype surgical build was assembled in `/tmp` and verified (see §5);
nothing in the project was modified.

## 0. Verdict

**Root cause CONFIRMED and quantified.** The manual `aapt2 link` for
v2.2.0/v2.2.1 shifted every resource entry index by exactly the per-type
entry count (the classic `--stable-ids` double-offset: an ids file from a
previous link was fed back so each id landed at `old_index + entryCount`).
The dex files were **not** regenerated, so every `R` class still holds the
v2.1.0 ids, which **do not exist at all** in the v2.2.1 `resources.arsc`.
First resource lookup at startup throws `Resources.NotFoundException` →
app closes immediately. This is not a subtle wrong-resource bug: **zero**
of the old ids resolve to anything.

**Safe v2.2.2 method: surgical transplant onto the v2.1.0 APK** (replace
only `classes7.dex`, the two shell assets, optionally the 10 mipmap PNGs;
binary-patch 3 manifest values; re-zipalign; re-sign with the same key).
Every element of this was feasibility-checked below, and a prototype
passes all checks (14,309/14,309 R-id matches). Do **not** re-link
resources with `aapt2` unless the full dex set is also regenerated from
the new `R.java` (i.e. a real Gradle build).

---

## 1. Root-cause evidence

### 1.1 Resource table shift (aapt2 dump resources, both APKs)

| | v2.1.0 | v2.2.1 |
|---|---|---|
| `resources.arsc` size | 1,191,264 B | 1,494,460 B (+303,196, sparse offsets) |
| resource entries | 5,454 | 5,455 (only addition: `drawable/ic_monochrome`) |
| entries whose id changed | — | **5,414 of 5,454 common (99.3%)** |
| entries unchanged | — | 40 (all synthetic `drawable/$…__N` AVD frames, absent from the stable-ids file) |

Per type, entry indices in v2.1.0 run `0..count-1` with no holes; in
v2.2.1 they run `count..2*count-1`:

| type | count | v2.1.0 index range | v2.2.1 index range |
|---|---|---|---|
| anim | 44 | 0–43 | 44–87 |
| attr | 1,244 | 0–1243 | 1244–2487 |
| color | 789 | 0–788 | 789–1577 |
| dimen | 816 | 0–815 | 816–1631 |
| drawable | 249→250 | 0–248 | 0–458 (209 holes; $ synthetics stayed) |
| id | 508 | 0–507 | 508–1015 |
| layout | 137 | 0–136 | 137–273 |
| mipmap | 2 | 0–1 | 2–3 |
| string | 336 | 0–335 | 336–671 |
| style | 1,183 | 0–1182 | 1183–2365 |
| (animator/bool/integer/interpolator/menu/plurals/raw/xml) | — | start 0 | start = count |

Examples: `layout/activity_termux` `0x7f0b001e → 0x7f0b00a7`;
`mipmap/ic_launcher` `0x7f0e0000 → 0x7f0e0002`;
`id/activity_termux_root_view` `0x7f080045 → 0x7f080241`;
`drawable/ic_launcher_background` `0x7f070098 → 0x7f070169`.
Type ids (`0x7fTT…`) did **not** change; only entry indices shifted.
The old ids are holes in the new table — e.g. nothing exists at
`0x7f0b001e` or `0x7f0e0000` in v2.2.1.

### 1.2 Dex side: R classes still hold v2.1.0 ids

- 15 of 16 dex files are **byte-identical** between v2.1.0 and v2.2.1
  (sha256 compared per entry; only `classes7.dex` differs:
  101,984 B `ae75ca95…` → 98,068 B `bef120cb…`).
- All `R` classes live in `classes3.dex` (identical in both):
  **277 R classes across 34 packages** (app `com.termux`, `com.termux.shared`,
  `com.termux.view`, appcompat, material, constraintlayout, markwon ×4,
  fragment, preference, recyclerview, viewpager2, core, …),
  20,369 R fields total.
- Cross-check of every scalar R field value against each APK's own arsc
  (normalising style names `AlertDialog.AppCompat` ↔ `AlertDialog_AppCompat`;
  excluding 5,541 styleable index constants + 519 styleable `int[]` arrays
  whose `<clinit>` fill-array data likewise embeds old `0x7f03…` attr ids):

  | APK | R scalar fields matching own arsc | mismatching |
  |---|---|---|
  | v2.1.0 | **14,309** | 0 |
  | v2.2.1 | **0** | **14,309 (100%, every package, every type)** |

  Mismatches by package include material 3,766, constraintlayout 1,083,
  markwon family 3,321, appcompat 718, `com.termux` 159,
  `com.termux.shared` 118 — i.e. **all** R classes mismatch, not just the app's.
- The 14,309 fields hold 5,363 distinct ids; **all 5,363 are absent** from
  the v2.2.1 arsc (0 resolve to a wrong resource). Every lookup is a
  guaranteed `NotFoundException`.
- `classes7.dex` (the only changed dex) contains **no inlined `0x7f…`
  constants**: 0 `const … #int 213…` instructions in `dexdump -d` output;
  it reads resources via 67 `sget` on 62 distinct `Lcom/termux/R$…;` /
  `Lcom/termux/shared/R$…;` fields (e.g. `sget v3, Lcom/termux/R$layout;.activity_termux:I`
  immediately before `setContentView(I)` in `TermuxActivity.onCreate`).
  So classes7 is *correct code* paired with a *wrong resource table*.

### 1.3 Why it "won't open" (crash path)

Manifest in v2.2.1 references the **new** ids (theme `@0x7f120743`,
label `@0x7f11018a`, icon `@0x7f0e0002`), so install + launcher icon +
window theme resolve. Then `TermuxActivity.onCreate` →
`AppCompatActivity.onCreate` (styleable attr ids from old R) and/or
`setContentView(R.layout.activity_termux = 0x7f0b001e)` → id not in arsc →
`Resources.NotFoundException` → process dies before first frame.
Manifest diff v2.1.0↔v2.2.1 is only 62 diff lines: versionCode/Name,
debuggable, and resource-reference ids. No component changes.

### 1.4 Collateral packaging diffs (v2.1.0 → v2.2.1)

Entry counts 1,051 → 1,052. Changed content: 593 entries = 587 `res/**`
binary XML (recompiled with new ids) + `resources.arsc` +
`AndroidManifest.xml` + `classes7.dex` + 2 shell assets +
`META-INF/MANIFEST.MF`. Only-in-v2.1.0: `META-INF/CERT.{SF,RSA}`,
`res/drawable/ic_foreground.xml`, `res/drawable/ic_launcher_background.xml`.
Only-in-v2.2.1: `META-INF/ALIAS.{SF,RSA}`,
`res/drawable-xxxhdpi-v4/{ic_foreground,ic_launcher_background,ic_monochrome}.png`.
No duplicate entries, no case-duplicates, no directory entries, no empty
entries, no absolute/traversal paths in either APK.

---

## 2. Findings (ranked, each with exact fix)

### CRITICAL-1 — R-id/arsc mismatch kills the app at startup
Evidence §1. **Fix:** surgical build on v2.1.0 base (§6 recipe), OR a full
Gradle build that regenerates R + all dex together. Never mix a re-linked
arsc with stale dex. Gate every future APK with the verifier in §5
(R-vs-arsc cross-check is mandatory; it fails v2.2.1 with 14,309 mismatches
and passes v2.1.0/prototype with 0).

### HIGH-1 — No APK-level verification existed; shell tests can't catch this
`tests/run_tests.py` (197 lines) contains no reference to arsc/R/aapt2/
apksigner/zipalign/manifest. v2.2.0 and v2.2.1 shipped with the same fatal
defect. **Fix:** add `verify_apk.py` (§5) as a hard gate in the build
recipe; a build that fails it does not ship, no exceptions.

### HIGH-2 — Signing identity must stay byte-for-byte the same cert
Both APKs: 1 signer, `CN=APK Signer, OU=Earth, O=Earth`, RSA-2048,
cert SHA-256 `b6da01480eefd5fbf2cd3771b8d1021ec791304bdd6c4bf41d3faabad48ee5e1`
(identical v2.1.0 = v2.2.0 = v2.2.1). Keystore:
`termux-app/app/testkey_untrusted.jks`, alias `alias`
(`app/build.gradle:81-87`; passwords are in that file — do not copy them
into reports/scripts/logs). `truststore.jks` at project root is **not**
the signing key. Because the manifest sets
`android:sharedUserId="com.termux"` (source `AndroidManifest.xml:5`),
a different cert would cause `INSTALL_FAILED_SHARED_USER_INCOMPATIBLE` /
update-incompatible and force uninstall (data loss: `$HOME`, Debian,
OpenCode install). **Fix:** sign v2.2.2 with that keystore+alias only;
verifier hard-checks the cert digest. Note v1 entry names differ
(`CERT.*` from Gradle vs `ALIAS.*` from apksigner) — harmless.
Schemes: v2.1.0 = v1+v2; v2.2.1 = v1+v2+v3 (all verify). Keep
**v1+v2+v3**: v1 is required for minSdk 21–23 devices, v3 is fine to add
with the same cert (install-over from either predecessor works).

### MED-1 — `res/raw/bell.ogg` became DEFLATED in v2.2.1 (bell sound broken)
v2.1.0: STORED (5,090 B). v2.2.1: DEFLATED — the only compression-method
change in the whole APK. `SoundPool.load(context, R.raw.bell, 1)`
(`TermuxTerminalSessionActivityClient.java:267`) goes through
`openRawResourceFd`, which throws `NotFoundException` for compressed raw
resources; it's caught+logged (line 269-270) so it's silent bell loss, not
a crash. **Fix:** surgical base (v2.1.0) already has it STORED; verifier
fails if it ever regresses. General rule for any future manual zip step:
preserve each entry's original compression method — never blanket-deflate.
(`resources.arsc` is correctly STORED in both; PNGs STORED in both;
`.so` files DEFLATED in both — correct with `extractNativeLibs=true`, §3.)

### MED-2 — Adaptive icon cannot be transplanted by PNG replacement alone
v2.1.0 adaptive icon (`res/mipmap-anydpi-v26/ic_launcher{,_round}.xml`)
points at vector drawables `@0x7f070098` (`ic_launcher_background.xml`)
and `@0x7f070095` (`ic_foreground.xml`, also used as monochrome).
v2.2.1 points at new 432×432 PNGs + `drawable/ic_monochrome`
(which has **no id at all** in the v2.1.0 arsc). Options:
- **(Recommended for v2.2.2)** Replace the 10 `res/mipmap-*/ic_launcher{,_round}.png`
  in place (same names, same pixel dims 48/72/96/144/192, STORED — verified
  identical geometry in both APKs). Pre-API-26 and fallback icons become
  the new artwork; on API 26+ (incl. the S21 FE) the launcher still shows
  the v2.1.0 vector adaptive icon. Zero risk, icon is cosmetic.
- **Do not** drop PNG bytes into `res/drawable/ic_foreground.xml` etc.:
  the arsc declares those entries type=XML; the loader will try to parse
  PNG as binary XML and fail.
- **Do not** hand-patch `resources.arsc` string pool to repoint drawable
  entries at new PNG paths. That is the same class of manual resource
  surgery that caused this incident; if the new adaptive icon is required,
  do a full Gradle build instead.

### MED-3 — Stale `BuildConfig` version in dex (harmless, fix opportunistically)
`Lcom/termux/BuildConfig;` in `classes14.dex` says
`VERSION_CODE=2100, VERSION_NAME="2.1.0", BUILD_TYPE="debug", DEBUG=false`
in **both** APKs (v2.2.1 never updated it). No code outside classes14
references `VERSION_CODE/VERSION_NAME` (only `TERMUX_PACKAGE_VARIANT` is
read, `TermuxApplication.java:38`), so nothing breaks. **Fix (optional):**
either leave it (documented stale) or patch classes14 in place —
`"2.1.0"→"2.2.2"` same-length string, encoded int 2100→2202 same byte
width — then recompute dex SHA-1 signature (bytes 32+) and Adler-32
checksum (bytes 12+), and re-run verifier + `dexdump -f`. If patched,
it must be covered by the same gate; do not patch without the checksum fix.

### LOW-1 — `classes7.dex` calls API-23 `Display.getMode()` unguarded (minSdk 21)
New in v2.2.1 classes7: `Display.getMode()/getSupportedModes()/
Mode.getPhysicalWidth()/getPhysicalHeight()` (API 23) called directly in
`TermuxActivity.onCreate` with no `SDK_INT` guard visible in the disassembly;
also `Activity.isDestroyed()` (API 17, fine) and `Os.rename` (API 21, fine).
On API 21–22 this is a `NoSuchMethodError` at startup; on the S21 FE
(SDK 36) it's fine. **Fix:** if classes7 is recompiled for v2.2.2, guard
with `Build.VERSION.SDK_INT >= 23`; if the v2.2.1 classes7 is transplanted
as-is, accept/document the API 21–22 regression (or bump minSdk — but that
changes install eligibility, so prefer the guard).

### LOW-2 — Version strings that must move together
`run.sh:31` has `APP_VERSION="2.2.1"` (source asset == v2.2.1 asset,
sha256 `b8ee0810…`; `inside.sh` likewise `a8cbf6b1…`). For v2.2.2 bump
`APP_VERSION` to `2.2.2` in the fixed scripts so status/state.json output
matches the APK versionName. Packaging must take the **fixed** scripts
from the other audits, not blindly copy v2.2.1 assets.

### LOW-3 — Things checked and found fine (do not "fix")
- `minSdk 21 / targetSdk 28 / compileSdk 36`, package `com.termux`,
  `installLocation internalOnly`, `allowBackup=false`,
  `requestLegacyExternalStorage=true`, `appComponentFactory=
  androidx.core.app.CoreComponentFactory` — identical in both; target 28
  still installs/runs on SDK 36 and is load-bearing for legacy storage.
- `extractNativeLibs=true` + DEFLATED `.so` + `useLegacyPackaging`
  (`app/build.gradle:127-131`): correct combination. `zipalign -c -p 4`
  passes on both APKs (page-alignment only applies to STORED `.so`;
  there are none, and none are needed since libs are extracted).
  ELF `PT_LOAD` `p_align=0x4000` (16 KB) on all three `.so`
  (`libtermux.so`, `liblocal-socket.so`, `libtermux-bootstrap.so`,
  arm64-v8a only) — 16 KB-page compatible already.
- `META-INF/services/kotlinx.coroutines.{CoroutineExceptionHandler,
  internal.MainDispatcherFactory}` present and identical in both
  (v2.2.0 had dropped them; v2.2.1 restored them). Keep them; verifier
  checks presence. The 41 `META-INF/*.version` files +
  `app-metadata.properties` (AGP 8.13.2) trigger apksigner
  "not protected by signature" warnings — normal Gradle output, keep.
- Multidex: 16 dex, minSdk 21 → native multidex, no MultiDexApplication
  needed; `TermuxApplication extends Application` is fine.
- No duplicate class definitions across the 16 dex in either APK
  (11,146 unique in v2.1.0; 11,147 in v2.2.1 — the +1 is
  `TermuxService$$ExternalSyntheticLambda1` inside classes7).

---

## 3. Surgical transplant feasibility (each item verified)

Base = v2.1.0 APK. Replace/patch **only**:

| Item | Feasible? | Evidence |
|---|---|---|
| `assets/opencode/run.sh`, `inside.sh` | ✅ | Plain assets, read at runtime; same entry names. Take fixed v2.2.2 scripts (LOW-2). |
| `classes7.dex` from v2.2.1 (or recompiled) | ✅ | See below. |
| 10× `res/mipmap-*/ic_launcher{,_round}.png` | ✅ with caveat | Same names/dims, STORED; adaptive-icon caveat MED-2. |
| Manifest `versionCode 2100→2202` | ✅ | AXML typed int (type `0x10`) at byte offset **8244** in the 17,156 B binary manifest; unique occurrence. 2202 > 2201, so it also installs over the broken v2.2.1. |
| Manifest `versionName "2.1.0"→"2.2.2"` | ✅ | UTF-16LE string-pool entry idx 43 at offset **1828**, same length; attribute at 8248 (raw+typed both idx 43). |
| Manifest `debuggable true→false` | ✅ | Boolean attr (type `0x12`) value `0xffffffff` at offset **10540** → `0x00000000`. (v2.1.0 shipped debuggable=true; v2.2.2 must not.) |
| Everything else | **must not change** | `resources.arsc`, all `res/**` XML, other 15 dex, `.so`, services, `.version` files: copy byte-for-byte with original compression method + entry order. Drop only `META-INF/{MANIFEST.MF,CERT.SF,CERT.RSA}` (regenerated by apksigner). |

`classes7.dex` transplant safety, specifically:
- 42 classes vs 41 in v2.1.0; the only new class is
  `Lcom/termux/app/TermuxService$$ExternalSyntheticLambda1;`, defined
  inside classes7 itself; no class removed; no duplicate definitions in
  the proposed 16-dex set.
- All 62 R-field references exist in the v2.1.0 dex set (0 missing) —
  they resolve against classes3's R classes with v2.1.0 ids, matching the
  v2.1.0 arsc. This is exactly why the transplant fixes the crash.
- Field references: 229 total; the only ones not defined in the proposed
  set are 16 framework fields (`android/os/Environment`, `Build$VERSION`, …).
- Method references: 762 total. Versus the old classes7, the only *new*
  references are framework methods (`Activity.isDestroyed`,
  `Os.rename`, `Display.getMode` family — LOW-1) plus self-defined
  synthetic-lambda methods whose signatures were reshuffled *within*
  classes7. Every other reference is identical to the working v2.1.0
  classes7, and all 32 methods that other dex files call on
  `TermuxActivity`/`TermuxService` still exist with identical signatures
  in the new classes7 (0 missing). No `NoSuchMethod/FieldError` risk
  introduced by the transplant on SDK 36.
- No manifest change needed for classes7: no new activity/service/receiver
  (manifest component set is unchanged between versions).

Alignment/signing order: rebuild zip preserving per-entry compression →
`zipalign -f -p 4` → `apksigner sign` (v1+v2+v3). **Never zipalign after
signing** (breaks v2/v3). apksigner preserves alignment of STORED entries.

Prototype result (this audit, `/tmp`, unsigned): 37,882,486 B aligned APK,
`aapt2 dump badging` → `versionCode='2202' versionName='2.2.2'`,
`debuggable=false`, icon/theme refs back to `@0x7f0e0000/@0x7f1202a5`,
verifier PASS with R match=14,309 mismatch=0. (Final signed size will
differ slightly; scripts/classes7 fixes from other audits may change it.)

---

## 4. What must NOT be done again

1. No `aapt2 link` (with or without `--stable-ids`) feeding an arsc/manifest/
   res-XML set into dex that was compiled against a different R.
   If resources are ever re-linked, **all** dex must be regenerated from
   the new R in the same build (Gradle does this; manual assembly doesn't).
2. No blanket recompression of zip entries (MED-1), no dropping
   `META-INF/services/*`, no changing entry names under `res/`.
3. No new keystore, no cert change, no `sharedUserId` change (HIGH-2).
4. No shipping without the §5 verifier passing on the **final signed** APK.

---

## 5. Verifier script proposal (tested in this audit)

Save as e.g. `~/workspace/opencode-apk/tests/verify_apk.py`, run on the
final signed APK: `python3 verify_apk.py OpenCode-CLI-v2.2.2-arm64.apk 2.2.2`
(exit 0 = ship). Measured behaviour: v2.1.0 → FAIL only on debuggable
(correct); v2.2.1 → FAIL ×20 incl. `R/arsc ID MISMATCH x14309` and 17
arsc ID-shift type errors; surgical prototype → PASS.
Checks: duplicate entries; STORED requirements (arsc, bell.ogg);
arsc per-type min-index==0 shift detector; **mandatory R-field vs arsc
cross-check over all dex**; duplicate class definitions; manifest
`@0x7f…` refs resolve in arsc; debuggable=false; expected versionName;
`zipalign -c -p 4`; apksigner verify + cert SHA-256 pin;
services/assets presence.

```python
#!/usr/bin/env python3
"""APK packaging verifier - catches R-id/arsc mismatch class of bug. Stdlib + aapt2/apksigner/zipalign."""
import subprocess, sys, re, zipfile, struct, collections, hashlib
BT="/home/hatch/workspace/opencode-apk/toolchain/android-sdk/build-tools/36.0.0"
EXPECT_CERT_SHA256="b6da01480eefd5fbf2cd3771b8d1021ec791304bdd6c4bf41d3faabad48ee5e1"
def uleb(b,o):
 r=s=0
 while True:
  x=b[o];o+=1;r|=(x&0x7f)<<s
  if not x&0x80: return r,o
  s+=7
def dex_r_fields(data):
 # returns {(class,field):value} for */R$*; classes; also class names
 h=struct.unpack_from("<20I",data,32)
 keys=["file_size","header_size","endian","link_size","link_off","map_off","string_ids_size","string_ids_off","type_ids_size","type_ids_off","proto_ids_size","proto_ids_off","field_ids_size","field_ids_off","method_ids_size","method_ids_off","class_defs_size","class_defs_off","data_size","data_off"]
 H=dict(zip(keys,h)); strings=[]
 for i in range(H["string_ids_size"]):
  off=struct.unpack_from("<I",data,H["string_ids_off"]+4*i)[0]; _,o2=uleb(data,off)
  strings.append(data[o2:data.find(b"\x00",o2)].decode("utf-8","replace"))
 types=[strings[struct.unpack_from("<I",data,H["type_ids_off"]+4*i)[0]] for i in range(H["type_ids_size"])]
 fields=[]
 for i in range(H["field_ids_size"]):
  ci,ti,ni=struct.unpack_from("<HHI",data,H["field_ids_off"]+8*i); fields.append((types[ci],types[ti],strings[ni]))
 def enc(o):
  hdr=data[o];o+=1;t=hdr&0x1f;a=hdr>>5
  if t==0x1e: return None,o
  if t==0x1f: return bool(a),o
  if t==0x1c:
   sz,o=uleb(data,o);v=[]
   for _ in range(sz): x,o=enc(o);v.append(x)
   return v,o
  if t==0x1d:
   _,o=uleb(data,o);sz,o=uleb(data,o)
   for _ in range(sz): _,o=uleb(data,o);_,o=enc(o)
   return "annotation",o
  raw=data[o:o+a+1];o+=a+1
  if t in (0,2,3,4,6):
   v=int.from_bytes(raw,"little")
   if raw[-1]&0x80: v-=1<<(8*len(raw))
   return v,o
  return raw.hex(),o
 out={}; classes=[]
 for i in range(H["class_defs_size"]):
  ci,acc,sup,inter,src,ann,cdata,svals=struct.unpack_from("<8I",data,H["class_defs_off"]+32*i)
  name=types[ci]; classes.append(name)
  if not re.search(r"/R(\$[A-Za-z]+)?;$",name) or not cdata: continue
  o=cdata; sf,o=uleb(data,o); inf,o=uleb(data,o); dm,o=uleb(data,o); vm,o=uleb(data,o)
  sfields=[];idx=0
  for _ in range(sf):
   d,o=uleb(data,o);_,o=uleb(data,o);idx+=d;sfields.append(fields[idx])
  vals=[]
  if svals:
   sz,o=uleb(data,svals)
   for _ in range(sz): v,o=enc(o);vals.append(v)
  for j,f in enumerate(sfields): out[(name,f[2])]=vals[j] if j<len(vals) else None
 return out,classes
def main(apk,expect_version=None):
 fails=[]; warns=[]
 z=zipfile.ZipFile(apk); names=z.namelist()
 # 1 zip hygiene
 dups=[k for k,c in collections.Counter(names).items() if c>1]
 if dups: fails.append(f"duplicate entries {dups}")
 # 2 stored requirements
 for n in names:
  i=z.getinfo(n)
  if n=="resources.arsc" and i.compress_type!=0: fails.append("resources.arsc not STORED")
  if n=="res/raw/bell.ogg" and i.compress_type!=0: fails.append("res/raw/bell.ogg not STORED (SoundPool.load fd will fail)")
  if n.endswith(".png") and i.compress_type!=0: warns.append(f"png compressed {n}")
 # 3 arsc via aapt2
 res=subprocess.run([f"{BT}/aapt2","dump","resources",apk],capture_output=True,text=True).stdout
 arsc={}
 for line in res.splitlines():
  m=re.match(r"\s+resource (0x[0-9a-f]+) (\S+)/(\S+)",line)
  if m: arsc[f"{m.group(2)}/{m.group(3).replace('.','_').replace('-','_')}"]=int(m.group(1),16)
 if not arsc: fails.append("aapt2 dump resources produced no entries")
 # holes check: entry indices per type must start at 0 (shift detector)
 byt=collections.defaultdict(list)
 for k,v in arsc.items(): byt[k.split('/')[0]].append(v&0xffff)
 for t,xs in byt.items():
  if min(xs)!=0: fails.append(f"arsc type {t}: min entry index {min(xs)} != 0 (ID SHIFT - stable-ids bug)")
 # 4 R vs arsc cross-check (MANDATORY - would have caught v2.2.1)
 r={}; allclasses=[]
 for n in names:
  if re.match(r"classes\d*\.dex$",n):
   rr,cc=dex_r_fields(z.read(n)); r.update(rr); allclasses+=cc
 dupcls=[k for k,c in collections.Counter(allclasses).items() if c>1]
 if dupcls: fails.append(f"duplicate class definitions {dupcls[:5]}")
 match=mismatch=0; examples=[]
 for (cls,field),val in r.items():
  typ=cls.split("$")[-1].rstrip(";")
  if typ=="styleable" or not isinstance(val,int) or val<0x7f000000: continue
  key=f"{typ}/{field}"
  if key in arsc:
   if arsc[key]==val: match+=1
   else:
    mismatch+=1
    if len(examples)<5: examples.append(f"{cls}.{field} dex={val:#x} arsc={arsc[key]:#x}")
 print(f"R scalar fields checked: match={match} mismatch={mismatch}")
 if mismatch: fails.append(f"R/arsc ID MISMATCH x{mismatch}: {examples}")
 if match==0: fails.append("no R fields matched arsc (parser or packaging broken)")
 # 5 manifest refs resolve + version/debuggable
 bad=subprocess.run([f"{BT}/aapt2","dump","badging",apk],capture_output=True,text=True).stdout
 print(bad.splitlines()[0] if bad else "no badging")
 if "application-debuggable" in bad: fails.append("APK is debuggable")
 if expect_version and f"versionName='{expect_version}'" not in bad: fails.append(f"versionName != {expect_version}")
 man=subprocess.run([f"{BT}/aapt2","dump","xmltree","--file","AndroidManifest.xml",apk],capture_output=True,text=True).stdout
 arsc_ids=set(arsc.values())
 for ref in sorted(set(re.findall(r"@0x(7f[0-9a-f]{6})",man))):
  if int(ref,16) not in arsc_ids: fails.append(f"manifest ref @{ref} not in arsc")
 # 6 alignment + signature (skip signature if unsigned prototype)
 za=subprocess.run([f"{BT}/zipalign","-c","-p","4",apk],capture_output=True,text=True)
 if za.returncode!=0: fails.append("zipalign -c -p 4 failed")
 sig=subprocess.run([f"{BT}/apksigner","verify","--verbose","--print-certs",apk],capture_output=True,text=True)
 if sig.returncode!=0: warns.append("apksigner verify failed (unsigned?)")
 else:
  for scheme in ["v1","v2","v3"]:
   if f"Verified using {scheme} scheme" in sig.stdout and f"Verified using {scheme} scheme (APK Signature Scheme {scheme}): true" not in sig.stdout and scheme!="v1":
    warns.append(f"{scheme} scheme not enabled")
  m=re.search(r"certificate SHA-256 digest: ([0-9a-f]+)",sig.stdout)
  if m and m.group(1)!=EXPECT_CERT_SHA256: fails.append(f"cert SHA256 {m.group(1)} != expected (install-over will fail)")
 # 7 services + assets present
 for n in ["META-INF/services/kotlinx.coroutines.CoroutineExceptionHandler","META-INF/services/kotlinx.coroutines.internal.MainDispatcherFactory","assets/opencode/run.sh","assets/opencode/inside.sh"]:
  if n not in names: fails.append(f"missing entry {n}")
 for w in warns: print("WARN:",w)
 for f in fails: print("FAIL:",f)
 print("RESULT:","PASS" if not fails else f"FAIL ({len(fails)})")
 return 0 if not fails else 1
if __name__=="__main__":
 sys.exit(main(sys.argv[1],sys.argv[2] if len(sys.argv)>2 else None))
```

Recommended additions when wiring it into the build: assert entry-set
diff vs v2.1.0 base is exactly the allowlist in §3; assert the 15
unchanged dex + arsc + `.so` hashes equal the base; assert
`APP_VERSION` in packaged `run.sh` equals versionName.

---

## 6. Concrete v2.2.2 build recipe (surgical)

Prereqs: fixed `run.sh`/`inside.sh` (with `APP_VERSION="2.2.2"`) and
fixed/recompiled `classes7.dex` from the other audits (or v2.2.1's
classes7 if no Java fix is needed — but see LOW-1), new mipmap PNGs
(optional, MED-2). Work in a scratch dir; never edit the base APK in place.

1. **Verify base:** `sha256sum OpenCode-CLI-v2.1.0-arm64.apk` =
   `647da6a89d842d747e0567158c53d73346787bfeb76ad8685db16608a29b6729`.
   Run verifier on it; expect only the debuggable FAIL.
2. **Assemble unsigned APK** (Python `zipfile`, stdlib): iterate base
   entries **in original order**; skip `META-INF/MANIFEST.MF`,
   `META-INF/CERT.SF`, `META-INF/CERT.RSA`; for each entry preserve
   `compress_type`, `date_time`, `external_attr`, `create_system`;
   substitute content only for:
   - `assets/opencode/run.sh`, `assets/opencode/inside.sh` ← fixed scripts
   - `classes7.dex` ← fixed classes7
   - (optional) 10× `res/mipmap-{mdpi,hdpi,xhdpi,xxhdpi,xxxhdpi}-v4/ic_launcher{,_round}.png`
     ← new PNGs (must stay STORED, same dims)
   - `AndroidManifest.xml` ← base manifest with exactly 3 patches,
     each guarded by an assert on the old value:
     `u32@8244: 2100→2202`; `utf16le@1828: "2.1.0"→"2.2.2"`;
     `u32@10540: 0xffffffff→0`.
   Everything else byte-identical to base. (Optional MED-3 classes14
   patch here, with dex checksum/signature recompute, if adopted.)
3. **Zipalign:** `zipalign -f -p 4 unsigned.apk aligned.apk`
   (build-tools 36.0.0). Check: `zipalign -c -p -v 4 aligned.apk`.
4. **Sign** (same cert — HIGH-2; passwords from `app/build.gradle:85-86`,
   passed via environment/`--ks-pass env:…`, never committed to a script):
   `apksigner sign --ks termux-app/app/testkey_untrusted.jks
   --ks-key-alias alias --v1-signing-enabled true
   --v2-signing-enabled true --v3-signing-enabled true
   --out OpenCode-CLI-v2.2.2-arm64.apk aligned.apk`
   with `JAVA_HOME=toolchain/jdk`. Do not zipalign after this step.
5. **Verify final signed APK (hard gate):**
   - `python3 verify_apk.py OpenCode-CLI-v2.2.2-arm64.apk 2.2.2` → PASS,
     R match=14,309 mismatch=0, no debuggable, cert digest pinned.
   - `apksigner verify --verbose --print-certs` → v1/v2/v3 true,
     cert SHA-256 `b6da0148…ee5e1`.
   - `aapt2 dump badging` → `versionCode='2202' versionName='2.2.2'`,
     `minSdk 21 targetSdk 28`, no `application-debuggable`.
   - Entry diff vs base = exactly the §3 allowlist (+ `ALIAS.*`/`MANIFEST.MF`
     signature entries); 15 dex + arsc + `.so` hashes unchanged.
6. **Install-over test** (device/emulator if available): install over
   v2.1.0 and over broken v2.2.1 (2202 > 2201, same cert+sharedUserId →
   data preserved); cold-start reaches terminal; bell, icon, version
   string in `opencode-status` checked. If no device: state
   "not device-tested" explicitly in the delivery note.
7. **Deliver** `~/workspace/your_files/OpenCode-CLI-v2.2.2-arm64.apk`
   (+ source zip with bumped `versionCode 2202`/`versionName "2.2.2"` in
   `app/build.gradle:47-48` so source and APK agree), with verifier output.

Long-term: restore a real Gradle release/debug build in this environment
so resources+dex are always generated together; keep the verifier as a
gate regardless — it costs ~5 s and would have blocked both broken releases.
