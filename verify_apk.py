#!/usr/bin/env python3
"""APK packaging verifier for OpenCode (v2.6.0 gate).

Extracted and hardened from audits-v222/01-packaging.md section 5.
Catches the v2.2.0/v2.2.1 killer: resources.arsc re-linked by aapt2 with
shifted ids while dex R classes kept the old ids (14,309 mismatches,
Resources.NotFoundException on first lookup, app won't open).

Usage:
  python3 verify_apk.py <apk> [expected-versionName] [--allow-unsigned]
                                [--base <baseline.apk>] [--allow-classes8]

--allow-classes8 (touch work): classes8.dex may differ from baseline,
but then it must pass extra checks: no class definitions duplicating
other dex, R-field references subset of the baseline R set, and no
inlined 0x7f...... constants in its bytecode. Requires --base.

Exit 0 = PASS (ship), 1 = FAIL. Stdlib + SDK build-tools (aapt2,
apksigner, zipalign) from ./toolchain. Never prints signing passwords
(it never reads them; verification needs none).
"""
import argparse
import collections
import hashlib
import os
import pathlib
import re
import struct
import subprocess
import sys
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent
BT = ROOT / "toolchain/android-sdk/build-tools/36.0.0"
JDK = ROOT / "toolchain/jdk"
# Cert of v2.1.0 = v2.2.0 = v2.2.1 (audit 01, HIGH-2). Changing it breaks
# install-over (sharedUserId=com.termux) and forces uninstall/data loss.
EXPECT_CERT_SHA256 = "b6da01480eefd5fbf2cd3771b8d1021ec791304bdd6c4bf41d3faabad48ee5e1"
REQUIRED_ENTRIES = (
    "META-INF/services/kotlinx.coroutines.CoroutineExceptionHandler",
    "META-INF/services/kotlinx.coroutines.internal.MainDispatcherFactory",
    "assets/opencode/run.sh",
    "assets/opencode/inside.sh",
    "assets/fonts/Geist-Regular.ttf",
    "assets/fonts/Geist-Medium.ttf",
    "assets/fonts/Newsreader-Medium.ttf",
    "assets/fonts/OFL.txt",
)


def tool_env():
    env = dict(os.environ)
    if JDK.is_dir():
        env["JAVA_HOME"] = str(JDK)
        env["PATH"] = str(JDK / "bin") + os.pathsep + env.get("PATH", "")
    return env


def run_tool(name, *args):
    return subprocess.run([str(BT / name), *args], capture_output=True,
                          text=True, env=tool_env())


# ---------------------------------------------------------------- dex R fields
def _uleb(b, o):
    r = s = 0
    while True:
        x = b[o]
        o += 1
        r |= (x & 0x7F) << s
        if not x & 0x80:
            return r, o
        s += 7


def dex_r_fields(data):
    """-> ({(class, field): static value} for */R$*; classes, [class names])"""
    keys = ["file_size", "header_size", "endian", "link_size", "link_off",
            "map_off", "string_ids_size", "string_ids_off", "type_ids_size",
            "type_ids_off", "proto_ids_size", "proto_ids_off", "field_ids_size",
            "field_ids_off", "method_ids_size", "method_ids_off",
            "class_defs_size", "class_defs_off", "data_size", "data_off"]
    H = dict(zip(keys, struct.unpack_from("<20I", data, 32)))
    strings = []
    for i in range(H["string_ids_size"]):
        off = struct.unpack_from("<I", data, H["string_ids_off"] + 4 * i)[0]
        _, o2 = _uleb(data, off)
        strings.append(data[o2:data.find(b"\x00", o2)].decode("utf-8", "replace"))
    types = [strings[struct.unpack_from("<I", data, H["type_ids_off"] + 4 * i)[0]]
             for i in range(H["type_ids_size"])]
    fields = []
    for i in range(H["field_ids_size"]):
        ci, ti, ni = struct.unpack_from("<HHI", data, H["field_ids_off"] + 8 * i)
        fields.append((types[ci], types[ti], strings[ni]))

    def enc(o):
        hdr = data[o]
        o += 1
        t, a = hdr & 0x1F, hdr >> 5
        if t == 0x1E:
            return None, o
        if t == 0x1F:
            return bool(a), o
        if t == 0x1C:  # array
            sz, o = _uleb(data, o)
            vals = []
            for _ in range(sz):
                v, o = enc(o)
                vals.append(v)
            return vals, o
        if t == 0x1D:  # annotation
            _, o = _uleb(data, o)
            sz, o = _uleb(data, o)
            for _ in range(sz):
                _, o = _uleb(data, o)
                _, o = enc(o)
            return "annotation", o
        raw = data[o:o + a + 1]
        o += a + 1
        if t in (0, 2, 3, 4, 6):
            v = int.from_bytes(raw, "little")
            if raw and raw[-1] & 0x80:
                v -= 1 << (8 * len(raw))
            return v, o
        return raw.hex(), o

    out, classes = {}, []
    for i in range(H["class_defs_size"]):
        ci, _acc, _sup, _inter, _src, _ann, cdata, svals = \
            struct.unpack_from("<8I", data, H["class_defs_off"] + 32 * i)
        name = types[ci]
        classes.append(name)
        if not re.search(r"/R(\$[A-Za-z]+)?;$", name) or not cdata:
            continue
        o = cdata
        sf, o = _uleb(data, o)
        _inf, o = _uleb(data, o)
        _dm, o = _uleb(data, o)
        _vm, o = _uleb(data, o)
        sfields, idx = [], 0
        for _ in range(sf):
            d, o = _uleb(data, o)
            _accf, o = _uleb(data, o)
            idx += d
            sfields.append(fields[idx])
        vals = []
        if svals:
            sz, o = _uleb(data, svals)
            for _ in range(sz):
                v, o = enc(o)
                vals.append(v)
        for j, f in enumerate(sfields):
            out[(name, f[2])] = vals[j] if j < len(vals) else None
    return out, classes


# ------------------------------------------------- classes8 (touch) checks
# Instruction widths in 16-bit code units, by opcode (dex format spec).
# Unused/quick opcodes get width 1; they never appear in d8 output, and
# a desync would surface as bogus constants in the scanner tests.
_DEX_WIDTHS = (
    [1, 1, 2, 3, 1, 2, 3, 1, 2, 3, 1, 1, 1, 1, 1, 1]      # 00-0f
    + [1, 1, 1, 2, 3, 2, 2, 3, 5, 2, 2, 3, 2, 1, 1, 2]    # 10-1f
    + [2, 1, 2, 2, 3, 3, 3, 1, 1, 2, 3, 3, 3, 2, 2, 2]    # 20-2f
    + [2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1]    # 30-3f
    + [1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2]    # 40-4f
    + [2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2]    # 50-5f
    + [2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 3]    # 60-6f
    + [3, 3, 3, 1, 3, 3, 3, 3, 3, 1, 1, 1, 1, 1, 1, 1]    # 70-7f
    + [1] * 16                                              # 80-8f
    + [2] * 16                                              # 90-9f
    + [2] * 16                                              # a0-af
    + [1] * 16                                              # b0-bf
    + [1] * 16                                              # c0-cf
    + [2] * 16                                              # d0-df
    + [2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]    # e0-ef
    + [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 4, 3, 4, 3, 2, 2]    # f0-ff
)
assert len(_DEX_WIDTHS) == 256


def _dex_header(data):
    keys = ["file_size", "header_size", "endian", "link_size", "link_off",
            "map_off", "string_ids_size", "string_ids_off", "type_ids_size",
            "type_ids_off", "proto_ids_size", "proto_ids_off", "field_ids_size",
            "field_ids_off", "method_ids_size", "method_ids_off",
            "class_defs_size", "class_defs_off", "data_size", "data_off"]
    return dict(zip(keys, struct.unpack_from("<20I", data, 32)))


def _dex_strings_types(data, H):
    strings = []
    for i in range(H["string_ids_size"]):
        off = struct.unpack_from("<I", data, H["string_ids_off"] + 4 * i)[0]
        _, o2 = _uleb(data, off)
        strings.append(data[o2:data.find(b"\x00", o2)].decode("utf-8", "replace"))
    types = [strings[struct.unpack_from("<I", data, H["type_ids_off"] + 4 * i)[0]]
             for i in range(H["type_ids_size"])]
    return strings, types


def dex_field_refs(data):
    """-> [(class_descriptor, field_name)] for every field_id in the dex."""
    H = _dex_header(data)
    strings, types = _dex_strings_types(data, H)
    out = []
    for i in range(H["field_ids_size"]):
        ci, _ti, ni = struct.unpack_from("<HHI", data, H["field_ids_off"] + 8 * i)
        out.append((types[ci], strings[ni]))
    return out


def dex_inlined_r_constants(data):
    """-> [int] 0x7f...... values loaded by const instructions in any
    method. A replaced dex must reference R fields, never inline ids:
    inlined ids silently break if arsc ever shifts (v2.2.1 lesson).
    0x7fffffff (Integer.MAX_VALUE) is exempt: not a possible resource
    id (type byte 0xff) and common in ordinary Java code."""
    H = _dex_header(data)
    found = []
    for i in range(H["class_defs_size"]):
        cdata = struct.unpack_from("<I", data, H["class_defs_off"] + 32 * i + 24)[0]
        if not cdata:
            continue
        o = cdata
        counts = []
        for _ in range(4):
            n, o = _uleb(data, o)
            counts.append(n)
        for _ in range(counts[0] + counts[1]):  # fields: idx diff + access
            _, o = _uleb(data, o)
            _, o = _uleb(data, o)
        code_offs = []
        for group in counts[2:]:  # direct + virtual methods
            idx = 0
            for _ in range(group):
                d, o = _uleb(data, o)
                _, o = _uleb(data, o)
                code_off, o = _uleb(data, o)
                idx += d
                if code_off:
                    code_offs.append(code_off)
        for code_off in code_offs:
            insns_size = struct.unpack_from("<I", data, code_off + 12)[0]
            insns = struct.unpack_from(f"<{insns_size}H", data, code_off + 16)
            pc = 0
            while pc < insns_size:
                unit = insns[pc]
                if unit == 0x0100:      # packed-switch payload
                    pc += 4 + 2 * insns[pc + 1]
                    continue
                if unit == 0x0200:      # sparse-switch payload
                    pc += 2 + 4 * insns[pc + 1]
                    continue
                if unit == 0x0300:      # fill-array-data payload
                    width = insns[pc + 1]
                    size = insns[pc + 2] | (insns[pc + 3] << 16)
                    pc += 4 + (size * width + 1) // 2
                    continue
                op = unit & 0xFF
                if op == 0x14 and pc + 2 < insns_size:        # const
                    v = insns[pc + 1] | (insns[pc + 2] << 16)
                    if (v >> 24) == 0x7F and v != 0x7FFFFFFF:
                        found.append(v)
                elif op == 0x15 and pc + 1 < insns_size:      # const/high16
                    v = insns[pc + 1] << 16
                    if (v >> 24) == 0x7F and v != 0x7FFFFFFF:
                        found.append(v)
                elif op == 0x17 and pc + 2 < insns_size:      # const-wide/32
                    v = insns[pc + 1] | (insns[pc + 2] << 16)
                    if (v >> 24) == 0x7F and v != 0x7FFFFFFF:
                        found.append(v)
                elif op == 0x18 and pc + 4 < insns_size:      # const-wide
                    v = (insns[pc + 1] | (insns[pc + 2] << 16)
                         | (insns[pc + 3] << 32) | (insns[pc + 4] << 48))
                    if (v >> 24) == 0x7F and v < (1 << 32) and v != 0x7FFFFFFF:
                        found.append(v)
                pc += _DEX_WIDTHS[op]
    return found


def classes8_violations(data, other_classes, base_r_fields):
    """Checks for a replacement classes8.dex. other_classes: set of class
    descriptors defined by every OTHER dex that will ship. base_r_fields:
    set of (R class descriptor, field name) defined in the baseline.
    Returns list of violation strings (empty = ok)."""
    violations = []
    _r, classes = dex_r_fields(data)
    dup = sorted(set(classes) & set(other_classes))
    if dup:
        violations.append(f"classes8 duplicates {len(dup)} classes from other "
                          f"dex: {dup[:5]}")
    internal_dup = [k for k, c in collections.Counter(classes).items() if c > 1]
    if internal_dup:
        violations.append(f"classes8 defines classes twice: {internal_dup[:5]}")
    r_refs = {(cls, name) for cls, name in dex_field_refs(data)
              if re.search(r"/R(\$[A-Za-z]+)?;$", cls)}
    extra = sorted(r_refs - set(base_r_fields))
    if extra:
        violations.append(f"classes8 R-field refs not in baseline R set: "
                          f"{extra[:5]} ({len(extra)} total)")
    inlined = dex_inlined_r_constants(data)
    if inlined:
        violations.append(f"classes8 inlines {len(inlined)} 0x7f constants: "
                          f"{[hex(v) for v in inlined[:5]]}")
    return violations


def entry_hashes(apk_path):
    """{entry name: (sha256 hex, compress_type)} preserving zip order list too."""
    z = zipfile.ZipFile(apk_path)
    hashes = {}
    for info in z.infolist():
        hashes[info.filename] = (hashlib.sha256(z.read(info.filename)).hexdigest(),
                                 info.compress_type)
    return z.namelist(), hashes


def cert_sha256(apk_path):
    """apksigner verify --print-certs -> (returncode, stdout, cert sha256|None)"""
    sig = run_tool("apksigner", "verify", "--verbose", "--print-certs", str(apk_path))
    m = re.search(r"certificate SHA-256 digest: ([0-9a-f]+)", sig.stdout)
    return sig.returncode, sig.stdout + sig.stderr, (m.group(1) if m else None)


def verify(apk, expect_version=None, allow_unsigned=False, base=None,
           allow_classes8=False):
    """Returns (ok: bool, lines: list[str]). Prints nothing itself."""
    lines, fails, warns = [], [], []

    def fail(msg):
        fails.append(msg)

    def warn(msg):
        warns.append(msg)

    apk = str(apk)
    z = zipfile.ZipFile(apk)
    names = z.namelist()

    # 1. zip hygiene
    dups = [k for k, c in collections.Counter(names).items() if c > 1]
    if dups:
        fail(f"duplicate entries {dups}")

    # 2. STORED requirements (arsc mmap; bell.ogg via openRawResourceFd)
    for n in names:
        i = z.getinfo(n)
        if n == "resources.arsc" and i.compress_type != zipfile.ZIP_STORED:
            fail("resources.arsc not STORED")
        if n == "res/raw/bell.ogg" and i.compress_type != zipfile.ZIP_STORED:
            fail("res/raw/bell.ogg not STORED (SoundPool.load fd will fail)")
        if n.endswith(".png") and i.compress_type != zipfile.ZIP_STORED:
            warn(f"png compressed {n}")

    # 3. arsc via aapt2 + per-type min-index shift detector
    res = run_tool("aapt2", "dump", "resources", apk).stdout
    arsc = {}
    for line in res.splitlines():
        m = re.match(r"\s+resource (0x[0-9a-f]+) (\S+)/(\S+)", line)
        if m:
            key = f"{m.group(2)}/{m.group(3).replace('.', '_').replace('-', '_')}"
            arsc[key] = int(m.group(1), 16)
    if not arsc:
        fail("aapt2 dump resources produced no entries")
    by_type = collections.defaultdict(list)
    for k, v in arsc.items():
        by_type[k.split("/")[0]].append(v & 0xFFFF)
    for t, xs in sorted(by_type.items()):
        if min(xs) != 0:
            fail(f"arsc type {t}: min entry index {min(xs)} != 0 "
                 f"(ID SHIFT - stable-ids bug)")

    # 4. R fields vs arsc cross-check (MANDATORY - would have caught v2.2.1)
    r, all_classes = {}, []
    for n in names:
        if re.fullmatch(r"classes\d*\.dex", n):
            rr, cc = dex_r_fields(z.read(n))
            r.update(rr)
            all_classes += cc
    dup_cls = [k for k, c in collections.Counter(all_classes).items() if c > 1]
    if dup_cls:
        fail(f"duplicate class definitions {dup_cls[:5]}")
    match = mismatch = 0
    examples = []
    for (cls, field), val in r.items():
        typ = cls.split("$")[-1].rstrip(";")
        if typ == "styleable" or not isinstance(val, int) or val < 0x7F000000:
            continue
        key = f"{typ}/{field}"
        if key in arsc:
            if arsc[key] == val:
                match += 1
            else:
                mismatch += 1
                if len(examples) < 5:
                    examples.append(f"{cls}.{field} dex={val:#x} arsc={arsc[key]:#x}")
    lines.append(f"R scalar fields checked: match={match} mismatch={mismatch}")
    if mismatch:
        fail(f"R/arsc ID MISMATCH x{mismatch}: {examples}")
    if match == 0:
        fail("no R fields matched arsc (parser or packaging broken)")

    # 5. manifest: badging, debuggable, version, @refs resolve, APP_VERSION
    bad = run_tool("aapt2", "dump", "badging", apk).stdout
    lines.append(bad.splitlines()[0] if bad else "no badging")
    if "application-debuggable" in bad:
        fail("APK is debuggable")
    if expect_version and f"versionName='{expect_version}'" not in bad:
        fail(f"versionName != {expect_version}")
    man = run_tool("aapt2", "dump", "xmltree", "--file", "AndroidManifest.xml", apk).stdout
    arsc_ids = set(arsc.values())
    for ref in sorted(set(re.findall(r"@0x(7f[0-9a-f]{6})", man))):
        if int(ref, 16) not in arsc_ids:
            fail(f"manifest ref @{ref} not in arsc")
    # OpenCode Web runs in a WebView at http://127.0.0.1:4096; targetSdk 28
    # blocks cleartext unless the manifest opts in (v2.4.0 device error
    # net::ERR_CLEARTEXT_NOT_PERMITTED).
    m = re.search(r"usesCleartextTraffic\(0x010104ec\)="
                  r"(true|false|\(type 0x12\)0x([0-9a-f]+))", man)
    if not m:
        fail("manifest missing android:usesCleartextTraffic=true "
             "(WebView cleartext to 127.0.0.1 will be blocked)")
    elif m.group(1) == "false" or (m.group(2) and int(m.group(2), 16) == 0):
        fail("manifest android:usesCleartextTraffic=false "
             "(WebView cleartext to 127.0.0.1 will be blocked)")
    else:
        lines.append("manifest usesCleartextTraffic=true (0x010104ec)")
    if expect_version and "assets/opencode/run.sh" in names:
        run_sh = z.read("assets/opencode/run.sh").decode("utf-8", "replace")
        m = re.search(r'APP_VERSION="([^"]+)"', run_sh)
        if not m:
            fail("APP_VERSION not found in packaged run.sh")
        elif m.group(1) != expect_version:
            fail(f"APP_VERSION={m.group(1)} != versionName {expect_version}")

    # 6. alignment + signature + cert pin
    za = run_tool("zipalign", "-c", "-p", "4", apk)
    if za.returncode != 0:
        fail("zipalign -c -p 4 failed")
    rc, sig_out, cert = cert_sha256(apk)
    if rc != 0:
        (warn if allow_unsigned else fail)(
            "apksigner verify failed (unsigned or broken signature)")
    else:
        for scheme in ("v1", "v2", "v3"):
            if not re.search(rf"Verified using {scheme} scheme.*: true", sig_out):
                fail(f"{scheme} signing scheme not enabled/verified")
        lines.append(f"signing cert SHA-256: {cert}")
        if cert != EXPECT_CERT_SHA256:
            fail(f"cert SHA256 {cert} != expected pin (install-over will fail)")

    # 7. required entries
    for n in REQUIRED_ENTRIES:
        if n not in names:
            fail(f"missing entry {n}")

    # 8. optional baseline diff: unchanged dex/.so must hash-equal base.
    # resources.arsc may differ only by the documented in-place
    # patches: adaptive-icon u32 (patch_arsc_icon) + v2.6.0 rename
    # shortening display strings in their existing pool slots
    # (patch_arsc_rename). Same size, bounded diff; the R-id
    # cross-check above is the hard gate against id shifts.
    if allow_classes8 and not base:
        fail("--allow-classes8 requires --base (R-set subset check)")
    if base:
        _bn, bh = entry_hashes(base)
        _cn, ch = entry_hashes(apk)
        exempt_dex = {"classes7.dex"} | ({"classes8.dex"} if allow_classes8
                                         else set())
        for n in sorted(set(bh) & set(ch)):
            if (re.fullmatch(r"classes\d*\.dex", n) and n not in exempt_dex) \
                    or n.endswith(".so"):
                if bh[n][0] != ch[n][0]:
                    fail(f"baseline entry changed unexpectedly: {n}")
        if allow_classes8:
            if "classes8.dex" not in names:
                fail("--allow-classes8 but no classes8.dex in APK")
            else:
                other_classes = set()
                for n in names:
                    if re.fullmatch(r"classes\d*\.dex", n) and n != "classes8.dex":
                        other_classes.update(dex_r_fields(z.read(n))[1])
                base_r_fields = set()
                with zipfile.ZipFile(base) as zb:
                    for n in zb.namelist():
                        if re.fullmatch(r"classes\d*\.dex", n):
                            base_r_fields.update(dex_r_fields(zb.read(n))[0])
                violations = classes8_violations(
                    z.read("classes8.dex"), other_classes, base_r_fields)
                for v in violations:
                    fail(v)
                if not violations:
                    lines.append("classes8 checks: no duplicate classes, "
                                 "R refs subset of baseline, "
                                 "no inlined 0x7f constants")
        if bh.get("resources.arsc", (None,))[0] != ch.get("resources.arsc", (None,))[0]:
            with zipfile.ZipFile(base) as zb, zipfile.ZipFile(apk) as za:
                b_arsc, a_arsc = zb.read("resources.arsc"), za.read("resources.arsc")
            diff = (sum(1 for x, y in zip(b_arsc, a_arsc) if x != y)
                    if len(b_arsc) == len(a_arsc) else -1)
            if diff < 0 or diff > 1024:
                fail(f"resources.arsc changed by {diff} bytes vs baseline "
                     f"(only icon + rename in-place patches are allowed)")
            elif b"OpenCode CLI" in a_arsc:
                fail("resources.arsc still contains 'OpenCode CLI' "
                     "(rename incomplete)")
            else:
                warn(f"resources.arsc icon+rename patches: {diff} bytes "
                     f"differ from baseline, size unchanged")

    for w in warns:
        lines.append(f"WARN: {w}")
    for f in fails:
        lines.append(f"FAIL: {f}")
    lines.append("RESULT: " + ("PASS" if not fails else f"FAIL ({len(fails)})"))
    return not fails, lines


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("apk")
    ap.add_argument("version", nargs="?", default=None,
                    help="expected versionName, e.g. 2.2.2")
    ap.add_argument("--allow-unsigned", action="store_true")
    ap.add_argument("--base", default=None, help="baseline APK for hash diff")
    ap.add_argument("--allow-classes8", action="store_true",
                    help="classes8.dex may differ from baseline (touch work); "
                         "enables duplicate/R-subset/inlined-const checks")
    args = ap.parse_args(argv)
    ok, lines = verify(args.apk, args.version,
                       allow_unsigned=args.allow_unsigned, base=args.base,
                       allow_classes8=args.allow_classes8)
    print("\n".join(lines))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
