#!/usr/bin/env python3
"""Reproducible surgical build of OpenCode v2.6.0 APK.

Method (audits-v222/01-packaging.md, the ONLY safe manual method):
base = known-good v2.1.0 APK (Gradle-built). Replace ONLY classes7.dex,
assets/opencode/run.sh, assets/opencode/inside.sh and the 10 mipmap PNGs
(same entry names, from the source tree res/mipmap-* by default, or from
--icon-apk; exact dimension match vs base required). App icon is the
official OpenCode avatar (icon/README.md). Android 8+ launchers use the
adaptive icon (mipmap-anydpi-v26/ic_launcher.xml -> @drawable/ic_foreground
vector), ignoring mipmap PNGs, and pointing that foreground at
@mipmap/ic_launcher would recurse (anydpi-v26 resolves back to the
adaptive-icon XML). So instead patch ONE u32 in resources.arsc: the
drawable/ic_foreground entry value (string-pool index of its file path)
is repointed from res/drawable/ic_foreground.xml to the existing pool
string res/mipmap-xxxhdpi-v4/ic_launcher.png. No resource id moves; the
adaptive foreground (and monochrome, same id in base) becomes the avatar
bitmap. The monochrome element is renamed to foreground in both adaptive
XMLs (same length) so themed-icon mode falls back to the normal icon
instead of tinting an opaque square. Binary-patch 3 manifest values in place (versionCode
2100->2600, versionName "2.1.0"->"2.6.0", debuggable true->false),
located by parsing the binary AXML and asserting old values first, and
add android:usesCleartextTraffic="true" to <application> by editing
the AXML string pool / resource map / start-element chunks directly
(ensure_cleartext_traffic; targetSdk 28 blocks cleartext by default,
which broke the OpenCode Web WebView at http://127.0.0.1:4096 with
net::ERR_CLEARTEXT_NOT_PERMITTED). No resource id moves: the new
attribute name string is inserted at the position that keeps the
resource map sorted by attribute id (as aapt2 emits it), every shifted
string-pool index in the manifest is remapped, and resources.arsc is
untouched by this.
Every other entry is copied byte-for-byte, in original order, with its
original compression type (resources.arsc / *.png / bell.ogg STORED,
.so DEFLATED, exactly as in the base). Old META-INF signature entries
are dropped, then zipalign -f -p 4 BEFORE signing, then apksigner
v1+v2+v3 with the same keystore/alias as every previous release
(cert must stay identical: sharedUserId=com.termux).

NEVER re-link resources with aapt2 here: that shifted every arsc id in
v2.2.0/v2.2.1 while dex R classes kept v2.1.0 ids -> app won't open.

Usage:
  python3 build_v222.py [--classes7 PATH] [--classes8 PATH] [--run-sh PATH]
                        [--inside-sh PATH] [--out PATH]
                        [--base PATH] [--icon-apk PATH] [--no-icons]
                        [--strict-assets] [--keep-intermediates]

--classes8 PATH (touch work, dist/classes8-touch.dex): also replace
classes8.dex. Only then is classes8.dex in the entry-diff whitelist,
and it must pass pre-assembly checks (no duplicate classes vs the
other shipped dex, R-field refs subset of the base R set, no inlined
0x7f constants; verify_apk.classes8_violations). The gate suite and
verify_apk.py are invoked with --allow-classes8 to re-check the
built APK. Without the flag, behavior is exactly as before.

Defaults: classes7 from the v2.2.1 APK, run.sh/inside.sh and mipmap
PNGs from the source tree, output
dist/OpenCode-v2.6.1-arm64.apk (relative to this script's dir;
explicit --out is relative to the caller's cwd).

Signing passwords are read at runtime from termux-app/app/build.gradle
and passed to apksigner via environment variables only. They are never
printed, logged, or written to any file by this script.

Self-verify (hard gate, nonzero exit on any failure; the APK file is
still left in place for inspection):
  tests/test_v222_gates.py --expect-version 2.6.0, verify_apk.py
  (R-id cross-check must be match>0 mismatch=0), apksigner verify
  v1+v2+v3 + cert SHA-256 == base cert, aapt2 badging 2600/2.6.0 + label OpenCode and
  not debuggable, entry diff vs base exactly within the whitelist,
  compression types + relative entry order preserved.
Exit codes: 0 = built + all gates PASS, 1 = built but a gate FAILED,
2 = build error (no trustworthy output).
"""
import argparse
import hashlib
import os
import pathlib
import re
import struct
import subprocess
import sys
import tempfile
import zipfile
import zlib

ROOT = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))
import verify_apk  # shared classes8 dex checks
BT = ROOT / "toolchain/android-sdk/build-tools/36.0.0"
JDK = ROOT / "toolchain/jdk"
KEYSTORE = ROOT / "termux-app/app/testkey_untrusted.jks"
KEY_ALIAS = "alias"  # audit 01 HIGH-2; app/build.gradle signingConfigs.debug
BUILD_GRADLE = ROOT / "termux-app/app/build.gradle"
SRC_ASSETS = ROOT / "termux-app/app/src/main/assets/opencode"
SRC_RES = ROOT / "termux-app/app/src/main/res"
DEFAULT_BASE = pathlib.Path.home() / "workspace/your_files/OpenCode-CLI-v2.1.0-arm64.apk"
DEFAULT_ICON_APK = pathlib.Path.home() / "workspace/your_files/OpenCode-CLI-v2.2.1-arm64.apk"
BASE_SHA256 = "647da6a89d842d747e0567158c53d73346787bfeb76ad8685db16608a29b6729"

VERSION_CODE_OLD, VERSION_CODE_NEW = 2100, 2601
VERSION_NAME_OLD, VERSION_NAME_NEW = "2.1.0", "2.6.1"

DROP_ENTRIES = {"META-INF/MANIFEST.MF", "META-INF/CERT.SF", "META-INF/CERT.RSA"}
MIPMAPS = [f"res/mipmap-{d}-v4/ic_launcher{s}.png"
           for d in ("mdpi", "hdpi", "xhdpi", "xxhdpi", "xxxhdpi")
           for s in ("", "_round")]
ADAPTIVE_ICONS = ["res/mipmap-anydpi-v26/ic_launcher.xml",
                  "res/mipmap-anydpi-v26/ic_launcher_round.xml"]
# Entry-diff whitelist vs base (content changes / additions / removals).
# resources.arsc: exactly one u32 (drawable/ic_foreground file path).
ALLOWED_CHANGED = {"classes7.dex", "assets/opencode/run.sh",
                   "assets/opencode/inside.sh", "AndroidManifest.xml",
                   "META-INF/MANIFEST.MF", "resources.arsc",
                   *MIPMAPS, *ADAPTIVE_ICONS}
FONT_ASSETS = ["assets/fonts/Geist-Regular.ttf",
               "assets/fonts/Geist-Medium.ttf",
               "assets/fonts/Newsreader-Medium.ttf",
               "assets/fonts/OFL.txt"]
ALLOWED_ADDED = {"META-INF/ALIAS.SF", "META-INF/ALIAS.RSA", *FONT_ASSETS}
ALLOWED_REMOVED = {"META-INF/CERT.SF", "META-INF/CERT.RSA"}


class BuildError(Exception):
    pass


def sha256_bytes(b):
    return hashlib.sha256(b).hexdigest()


def sha256_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def tool_env(extra=None):
    env = dict(os.environ)
    if JDK.is_dir():
        env["JAVA_HOME"] = str(JDK)
        env["PATH"] = str(JDK / "bin") + os.pathsep + env.get("PATH", "")
    if extra:
        env.update(extra)
    return env


def run(cmd, env=None, secrets=(), echo=True):
    """Run a tool, echoing its output with any secret value scrubbed.
    echo=False for verbose tools (apksigner warnings, aapt2 badging)
    whose output is summarised by the caller instead."""
    r = subprocess.run(cmd, capture_output=True, text=True, env=env or tool_env())
    out = (r.stdout or "") + (r.stderr or "")
    for s in secrets:
        if s:
            out = out.replace(s, "<redacted>")
    if echo and out.strip():
        print(out.rstrip())
    return r.returncode, out


# --------------------------------------------------------------- binary AXML
def _u16(b, o):
    return struct.unpack_from("<H", b, o)[0]


def _u32(b, o):
    return struct.unpack_from("<I", b, o)[0]


def parse_string_pool(b, o):
    """ResStringPool at o -> (strings, [(data_offset, encoding)], chunk_size).
    data_offset points at the first character byte of each string."""
    _typ, hs, size = _u16(b, o), _u16(b, o + 2), _u32(b, o + 4)
    count, _style, flags, strings_start, _styles = \
        struct.unpack_from("<IIIII", b, o + 8)
    utf8 = bool(flags & 0x100)
    strings, locations = [], []
    for i in range(count):
        p = o + strings_start + _u32(b, o + hs + 4 * i)
        if utf8:
            def rd(p):
                v = b[p]
                return (((v & 0x7F) << 8) | b[p + 1], p + 2) if v & 0x80 else (v, p + 1)
            _chars, p = rd(p)
            n, p = rd(p)
            strings.append(b[p:p + n].decode("utf-8", "replace"))
            locations.append((p, "utf-8"))
        else:
            n = _u16(b, p)
            p += 2
            if n & 0x8000:
                n = ((n & 0x7FFF) << 16) | _u16(b, p)
                p += 2
            strings.append(b[p:p + 2 * n].decode("utf-16-le", "replace"))
            locations.append((p, "utf-16-le"))
    return strings, locations, size


def parse_axml_attrs(data):
    """-> (strings, locations, [(element, attr, type, value, data_offset,
    raw_index)]). data_offset = file offset of the typed-value data u32."""
    if _u16(data, 0) != 0x0003:
        raise BuildError("AndroidManifest.xml is not binary AXML (bad magic)")
    strings, locations, attrs = [], [], []
    o, size = _u16(data, 2), _u32(data, 4)
    if size != len(data):
        raise BuildError(f"AXML size field {size} != file size {len(data)}")
    while o + 8 <= size:
        t, _h, sz = _u16(data, o), _u16(data, o + 2), _u32(data, o + 4)
        if sz <= 0:
            raise BuildError(f"AXML chunk at {o} has size {sz}")
        if t == 0x0001:  # string pool
            strings, locations, _ = parse_string_pool(data, o)
        elif t == 0x0102:  # start element
            def s(idx):
                return strings[idx] if 0 <= idx < len(strings) else f"#{idx}"
            el_name = s(_u32(data, o + 20))
            attr_start, attr_size, attr_count = \
                _u16(data, o + 24), _u16(data, o + 26), _u16(data, o + 28)
            for i in range(attr_count):
                ao = o + 16 + attr_start + i * attr_size
                attrs.append((el_name, s(_u32(data, ao + 4)), data[ao + 15],
                              _u32(data, ao + 16), ao + 16, _u32(data, ao + 8)))
        o += sz
    return strings, locations, attrs


ANDROID_NS_URI = "http://schemas.android.com/apk/res/android"
CLEARTEXT_ATTR = "usesCleartextTraffic"
CLEARTEXT_RES_ID = 0x010104EC  # android.R.attr.usesCleartextTraffic


def _axml_chunks(data):
    """[(offset, type, header_size, size)] for every top-level AXML chunk."""
    if _u16(data, 0) != 0x0003:
        raise BuildError("AndroidManifest.xml is not binary AXML (bad magic)")
    if _u32(data, 4) != len(data):
        raise BuildError(f"AXML size field {_u32(data, 4)} != file size {len(data)}")
    chunks, o = [], _u16(data, 2)
    while o + 8 <= len(data):
        t, hs, sz = _u16(data, o), _u16(data, o + 2), _u32(data, o + 4)
        if sz <= 0 or o + sz > len(data):
            raise BuildError(f"AXML chunk at {o} has size {sz}")
        chunks.append((o, t, hs, sz))
        o += sz
    if o != len(data):
        raise BuildError(f"AXML chunks end at {o}, file size {len(data)}")
    return chunks


def _encode_pool_string(s, utf8):
    if utf8:
        raw = s.encode("utf-8")

        def enc_len(n):
            return bytes([0x80 | (n >> 8), n & 0xFF]) if n > 0x7F else bytes([n])
        return enc_len(len(s)) + enc_len(len(raw)) + raw + b"\x00"
    raw = s.encode("utf-16-le")
    n = len(raw) // 2
    hdr = (struct.pack("<HH", 0x8000 | (n >> 16), n & 0xFFFF)
           if n > 0x7FFF else struct.pack("<H", n))
    return hdr + raw + b"\x00\x00"


def _rebuild_string_pool(strings, flags):
    """ResStringPool chunk (no styles) holding exactly `strings`."""
    utf8 = bool(flags & 0x100)
    header_size = 28
    strings_start = header_size + 4 * len(strings)
    offsets, blob = [], bytearray()
    for s in strings:
        offsets.append(len(blob))
        blob += _encode_pool_string(s, utf8)
    while (strings_start + len(blob)) % 4:
        blob.append(0)
    out = bytearray(struct.pack("<HHI", 0x0001, header_size,
                                strings_start + len(blob)))
    out += struct.pack("<IIIII", len(strings), 0, flags, strings_start, 0)
    for off in offsets:
        out += struct.pack("<I", off)
    out += blob
    return bytes(out)


def _resolved_attrs(data):
    """[(element, attr, type, value)] with string values resolved, so the
    list is comparable across a string-pool index remap."""
    strings, _loc, attrs = parse_axml_attrs(data)
    out = []
    for el, at, typ, val, _off, _raw in attrs:
        if typ == 0x03 and 0 <= val < len(strings):
            val = strings[val]
        out.append((el, at, typ, val))
    return out


def ensure_cleartext_traffic(data):
    """Return manifest AXML with <application
    android:usesCleartextTraffic="true">, adding the attribute by direct
    chunk editing if absent (idempotent: an existing attribute is set to
    true in place). The attribute-name string is inserted where it keeps
    the resource map sorted by attribute resource id, all shifted
    string-pool indices are remapped, and the attribute itself is
    inserted in resource-id order among <application>'s attributes,
    exactly as aapt2 would emit it. Nothing else changes; in particular
    no resources.arsc id is affected."""
    chunks = _axml_chunks(data)
    pool = next((c for c in chunks if c[1] == 0x0001), None)
    if pool is None:
        raise BuildError("manifest AXML has no string pool chunk")
    strings, _loc, _sz = parse_string_pool(data, pool[0])
    _cnt, style_count, pool_flags = struct.unpack_from("<III", data, pool[0] + 8)
    if style_count:
        raise BuildError("manifest string pool has styles; refusing to rebuild it")
    resmap_chunk = next((c for c in chunks if c[1] == 0x0180), None)
    resmap = []
    if resmap_chunk is not None:
        o, _t, hs, sz = resmap_chunk
        resmap = [_u32(data, o + hs + 4 * i) for i in range((sz - hs) // 4)]

    def s(idx):
        return strings[idx] if 0 <= idx < len(strings) else None

    app_chunks = [c for c in chunks if c[1] == 0x0102
                  and s(_u32(data, c[0] + 20)) == "application"]
    if len(app_chunks) != 1:
        raise BuildError(f"manifest: expected exactly 1 <application>, "
                         f"found {len(app_chunks)}")
    app_off = app_chunks[0][0]
    attr_start, attr_size, attr_count = (_u16(data, app_off + 24),
                                         _u16(data, app_off + 26),
                                         _u16(data, app_off + 28))
    if attr_size != 20:
        raise BuildError(f"manifest <application> attribute size {attr_size} != 20")
    app_attrs = []
    for i in range(attr_count):
        ao = app_off + 16 + attr_start + i * attr_size
        ns, name = _u32(data, ao), _u32(data, ao + 4)
        app_attrs.append((ao, ns, name))

    existing = [ao for ao, ns, name in app_attrs
                if s(name) == CLEARTEXT_ATTR and s(ns) == ANDROID_NS_URI]
    if len(existing) > 1:
        raise BuildError("manifest: duplicate usesCleartextTraffic attributes")
    if existing:
        ao = existing[0]
        name_idx = _u32(data, ao + 4)
        if name_idx < len(resmap) and resmap[name_idx] not in (0, CLEARTEXT_RES_ID):
            raise BuildError(f"manifest usesCleartextTraffic name idx {name_idx} "
                             f"maps to {resmap[name_idx]:#010x}, not "
                             f"{CLEARTEXT_RES_ID:#010x} - refusing to patch")
        out = bytearray(data)
        struct.pack_into("<I", out, ao + 8, 0xFFFFFFFF)       # rawValue: none
        struct.pack_into("<HBBI", out, ao + 12, 8, 0, 0x12, 0xFFFFFFFF)
        if name_idx < len(resmap):
            struct.pack_into("<I", out, resmap_chunk[0] + resmap_chunk[2]
                             + 4 * name_idx, CLEARTEXT_RES_ID)
            print("manifest usesCleartextTraffic already present: set to true")
            return bytes(out)
        # Attribute exists but the resource map is too short to name it:
        # fall through to the rebuild path with the string already pooled.
        insert_at = None
        new_strings = strings
        name_idx_new = name_idx
        new_resmap = resmap + [0] * (name_idx - len(resmap)) + [CLEARTEXT_RES_ID]
    else:
        if CLEARTEXT_RES_ID in resmap:
            raise BuildError("manifest resource map already contains "
                             "usesCleartextTraffic id but no such attribute")
        if ANDROID_NS_URI not in strings:
            raise BuildError("manifest string pool lacks the android namespace URI")
        if resmap and resmap == sorted(resmap):
            # Insert where the map stays sorted by attribute id (aapt2 order).
            insert_at = sum(1 for r in resmap if r < CLEARTEXT_RES_ID)
            new_resmap = resmap[:insert_at] + [CLEARTEXT_RES_ID] + resmap[insert_at:]
        else:
            insert_at = len(strings)
            new_resmap = (resmap + [0] * (insert_at - len(resmap))
                          + [CLEARTEXT_RES_ID])
        new_strings = strings[:insert_at] + [CLEARTEXT_ATTR] + strings[insert_at:]
        name_idx_new = insert_at

    def remap(idx):
        if insert_at is None or idx == 0xFFFFFFFF or idx < insert_at:
            return idx
        return idx + 1

    android_ns_idx = remap(strings.index(ANDROID_NS_URI))
    # Attribute position: resource-id order among <application> attributes.
    def attr_res_id(name_idx):
        return resmap[name_idx] if name_idx < len(resmap) else 0
    attr_pos = attr_count
    for i, (_ao, ns, name) in enumerate(app_attrs):
        if s(ns) == ANDROID_NS_URI and attr_res_id(name) > CLEARTEXT_RES_ID:
            attr_pos = i
            break
    new_attr = struct.pack("<IIIHBBI", android_ns_idx, name_idx_new,
                           0xFFFFFFFF, 8, 0, 0x12, 0xFFFFFFFF)

    before = _resolved_attrs(data)
    out = bytearray(data[:_u16(data, 2)])  # file header; size patched below
    resmap_written = False
    for o, t, hs, sz in chunks:
        chunk = bytearray(data[o:o + sz])
        if t == 0x0001:  # string pool: rebuilt with the inserted string
            chunk = bytearray(_rebuild_string_pool(new_strings, pool_flags))
            out += chunk
            if resmap_chunk is None:  # resource map goes right after the pool
                out += struct.pack("<HHI", 0x0180, 8, 8 + 4 * len(new_resmap))
                for r in new_resmap:
                    out += struct.pack("<I", r)
                resmap_written = True
            continue
        if t == 0x0180:  # resource map: rebuilt with the inserted id
            chunk = bytearray(struct.pack("<HHI", 0x0180, 8,
                                          8 + 4 * len(new_resmap)))
            for r in new_resmap:
                chunk += struct.pack("<I", r)
            resmap_written = True
        elif t in (0x0100, 0x0101):  # namespace start/end: prefix, uri
            struct.pack_into("<I", chunk, 16, remap(_u32(chunk, 16)))
            struct.pack_into("<I", chunk, 20, remap(_u32(chunk, 20)))
        elif t == 0x0102:  # start element
            struct.pack_into("<I", chunk, 16, remap(_u32(chunk, 16)))  # ns
            struct.pack_into("<I", chunk, 20, remap(_u32(chunk, 20)))  # name
            a_start, a_size, a_count = (_u16(chunk, 24), _u16(chunk, 26),
                                        _u16(chunk, 28))
            for i in range(a_count):
                ao = 16 + a_start + i * a_size
                struct.pack_into("<I", chunk, ao, remap(_u32(chunk, ao)))
                struct.pack_into("<I", chunk, ao + 4, remap(_u32(chunk, ao + 4)))
                struct.pack_into("<I", chunk, ao + 8, remap(_u32(chunk, ao + 8)))
                if chunk[ao + 15] == 0x03:  # typed string value
                    struct.pack_into("<I", chunk, ao + 16,
                                     remap(_u32(chunk, ao + 16)))
            if o == app_off and not existing:
                at = 16 + a_start + attr_pos * a_size
                chunk[at:at] = new_attr
                struct.pack_into("<H", chunk, 28, a_count + 1)
                struct.pack_into("<I", chunk, 4, sz + a_size)
                # idIndex/classIndex/styleIndex are 1-based attribute
                # positions (0 = none); shift those past the insertion.
                for field in (30, 32, 34):
                    v = _u16(chunk, field)
                    if v and v - 1 >= attr_pos:
                        struct.pack_into("<H", chunk, field, v + 1)
        elif t == 0x0103:  # end element: ns, name
            struct.pack_into("<I", chunk, 16, remap(_u32(chunk, 16)))
            struct.pack_into("<I", chunk, 20, remap(_u32(chunk, 20)))
        elif t == 0x0104:  # CDATA: data string idx + typed value
            struct.pack_into("<I", chunk, 16, remap(_u32(chunk, 16)))
            if chunk[20 + 3] == 0x03:
                struct.pack_into("<I", chunk, 24, remap(_u32(chunk, 24)))
        else:
            raise BuildError(f"manifest AXML chunk type {t:#06x} at {o} not "
                             f"understood; refusing to remap string indices")
        out += chunk
    if not resmap_written:
        raise BuildError("manifest resource map chunk was not rewritten")
    struct.pack_into("<I", out, 4, len(out))

    # Self-verify: pool, resource map, the new attribute, and that every
    # pre-existing attribute survived the index remap unchanged.
    strings2, _l, attrs2 = parse_axml_attrs(bytes(out))
    assert strings2 == new_strings, "string pool rebuild mismatch"
    hits = [a for a in attrs2 if a[0] == "application" and a[1] == CLEARTEXT_ATTR]
    assert len(hits) == 1 and hits[0][2] == 0x12 and hits[0][3] == 0xFFFFFFFF, hits
    chunks2 = _axml_chunks(bytes(out))
    rm2 = next(c for c in chunks2 if c[1] == 0x0180)
    resmap2 = [_u32(out, rm2[0] + rm2[2] + 4 * i)
               for i in range((rm2[3] - rm2[2]) // 4)]
    assert resmap2 == new_resmap and resmap2[name_idx_new] == CLEARTEXT_RES_ID
    after = _resolved_attrs(bytes(out))
    if not existing:
        after.remove(("application", CLEARTEXT_ATTR, 0x12, 0xFFFFFFFF))
    assert after == before, "pre-existing manifest attributes changed by remap"
    print(f"manifest usesCleartextTraffic=true added: string idx "
          f"{name_idx_new} (pool {len(strings)}->{len(new_strings)}), "
          f"resource map {len(resmap)}->{len(new_resmap)} entries "
          f"({CLEARTEXT_RES_ID:#010x} at {name_idx_new}), <application> "
          f"attribute {attr_pos} of {attr_count + (0 if existing else 1)}, "
          f"size {len(data)}->{len(out)}")
    return bytes(out)


def patch_manifest(data):
    """Patch versionCode/versionName/debuggable in place, by parsed offsets.
    Asserts every old value before touching it; re-parses to confirm."""
    strings, locations, attrs = parse_axml_attrs(data)

    def find(element, attr):
        hits = [a for a in attrs if a[0] == element and a[1] == attr]
        if len(hits) != 1:
            raise BuildError(f"manifest: expected exactly 1 {element}@{attr}, "
                             f"found {len(hits)}")
        return hits[0]

    vc = find("manifest", "versionCode")
    if vc[2] != 0x10 or vc[3] != VERSION_CODE_OLD:
        raise BuildError(f"manifest versionCode: type={vc[2]:#x} value={vc[3]}, "
                         f"expected int {VERSION_CODE_OLD} - refusing to patch")
    vn = find("manifest", "versionName")
    if vn[2] != 0x03 or not (0 <= vn[3] < len(strings)) \
            or strings[vn[3]] != VERSION_NAME_OLD:
        raise BuildError(f"manifest versionName: type={vn[2]:#x} idx={vn[3]}, "
                         f"expected string {VERSION_NAME_OLD!r} - refusing to patch")
    if vn[5] not in (0xFFFFFFFF, vn[3]):
        raise BuildError(f"manifest versionName raw idx {vn[5]} != typed idx {vn[3]}")
    # The version string pool entry must be referenced only by versionName,
    # otherwise patching it would silently rewrite other attributes.
    other_refs = [a for a in attrs
                  if a is not vn and (a[3] == vn[3] and a[2] == 0x03 or a[5] == vn[3])]
    if other_refs:
        raise BuildError(f"version string pool idx {vn[3]} also referenced by "
                         f"{[(a[0], a[1]) for a in other_refs]} - refusing to patch")
    dbg = find("application", "debuggable")
    if dbg[2] != 0x12 or dbg[3] != 0xFFFFFFFF:
        raise BuildError(f"manifest debuggable: type={dbg[2]:#x} value={dbg[3]:#x}, "
                         f"expected bool true - refusing to patch")
    if len(VERSION_NAME_NEW) != len(VERSION_NAME_OLD):
        raise BuildError("versionName patch must be same length")

    out = bytearray(data)
    struct.pack_into("<I", out, vc[4], VERSION_CODE_NEW)
    struct.pack_into("<I", out, dbg[4], 0)
    str_off, enc = locations[vn[3]]
    old_bytes = VERSION_NAME_OLD.encode(enc)
    if bytes(out[str_off:str_off + len(old_bytes)]) != old_bytes:
        raise BuildError("versionName string bytes not at parsed pool offset")
    out[str_off:str_off + len(old_bytes)] = VERSION_NAME_NEW.encode(enc)

    # Cleartext for the OpenCode Web WebView (http://127.0.0.1:4096):
    # targetSdk 28 defaults usesCleartextTraffic=false. This rebuilds
    # the string pool / resource map / <application> chunks (size grows);
    # the in-place patches above are unaffected (values, not offsets,
    # are re-verified below).
    out = bytearray(ensure_cleartext_traffic(bytes(out)))

    # Re-parse the patched manifest and confirm exactly the new values.
    strings2, _loc2, attrs2 = parse_axml_attrs(bytes(out))
    got = {(a[0], a[1]): a for a in attrs2}
    assert got[("manifest", "versionCode")][3] == VERSION_CODE_NEW
    assert strings2[got[("manifest", "versionName")][3]] == VERSION_NAME_NEW
    assert got[("application", "debuggable")][3] == 0
    assert got[("application", "usesCleartextTraffic")][2] == 0x12
    assert got[("application", "usesCleartextTraffic")][3] == 0xFFFFFFFF
    print(f"manifest patched: versionCode {VERSION_CODE_OLD}->{VERSION_CODE_NEW}, "
          f"versionName {VERSION_NAME_OLD}->{VERSION_NAME_NEW} ({enc}), "
          f"debuggable true->false, usesCleartextTraffic=true; "
          f"size {len(data)}->{len(out)}")
    return bytes(out)


# ------------------------------------------------- adaptive icon (arsc+AXML)
def _arsc_entries(data):
    """Parse resources.arsc -> {(type_name, entry_name):
    (resource_id, [(value_type, value_data, data_offset), ...])}.
    Only simple (non-complex) entries are recorded."""
    if _u16(data, 0) != 0x0002:
        raise BuildError("resources.arsc: bad magic")
    global_strings, entries = [], {}
    o, size = _u16(data, 2), _u32(data, 4)
    while o + 8 <= size:
        t, hs, sz = _u16(data, o), _u16(data, o + 2), _u32(data, o + 4)
        if sz <= 0:
            raise BuildError(f"resources.arsc chunk at {o} has size {sz}")
        if t == 0x0001:  # global string pool (file paths)
            global_strings, _loc, _ = parse_string_pool(data, o)
        elif t == 0x0200:  # package
            pkg_id = _u32(data, o + 8)
            type_strings_off = _u32(data, o + 8 + 4 + 256)
            key_strings_off = _u32(data, o + 8 + 4 + 256 + 8)
            type_strings, _l, _ = parse_string_pool(data, o + type_strings_off)
            key_strings, _l, _ = parse_string_pool(data, o + key_strings_off)
            po, pend = o + hs, o + sz
            while po + 8 <= pend:
                pt, phs, psz = _u16(data, po), _u16(data, po + 2), _u32(data, po + 4)
                if psz <= 0:
                    raise BuildError(f"arsc package chunk at {po} has size {psz}")
                if pt == 0x0201:  # ResTable_type (one config of one type)
                    type_id = data[po + 8]
                    entry_count = _u32(data, po + 12)
                    entries_start = _u32(data, po + 16)
                    type_name = (type_strings[type_id - 1]
                                 if 0 < type_id <= len(type_strings) else f"#{type_id}")
                    for idx in range(entry_count):
                        eoff = _u32(data, po + phs + 4 * idx)
                        if eoff == 0xFFFFFFFF:
                            continue
                        eo = po + entries_start + eoff
                        eflags, key_idx = _u16(data, eo + 2), _u32(data, eo + 4)
                        if eflags & 0x0001:  # complex entry: not a file path
                            continue
                        vtype, vdata = data[eo + 8 + 3], _u32(data, eo + 8 + 4)
                        name = (key_strings[key_idx]
                                if key_idx < len(key_strings) else f"#{key_idx}")
                        rid = (pkg_id << 24) | (type_id << 16) | idx
                        entries.setdefault((type_name, name), (rid, []))[1].append(
                            (vtype, vdata, eo + 8 + 4))
                po += psz
        o += sz
    return global_strings, entries


def patch_arsc_icon(data):
    """Repoint drawable/ic_foreground at the xxxhdpi launcher PNG by
    patching its value (global string-pool index) in place. Asserts the
    old path and that mipmap/ic_launcher keeps id 0x7f0e0000. Exactly
    one u32 changes; no resource id moves."""
    strings, entries = _arsc_entries(data)
    for key, expect_id in ((("mipmap", "ic_launcher"), 0x7F0E0000),
                           (("mipmap", "ic_launcher_round"), 0x7F0E0001),
                           (("drawable", "ic_launcher_background"), 0x7F070098)):
        if key not in entries or entries[key][0] != expect_id:
            raise BuildError(f"arsc {key}: id "
                             f"{entries.get(key, (None,))[0]}, expected {expect_id:#x}")
    fg_id, fg_values = entries.get(("drawable", "ic_foreground"), (None, []))
    if fg_id != 0x7F070095 or len(fg_values) != 1:
        raise BuildError(f"arsc drawable/ic_foreground: id={fg_id} "
                         f"values={fg_values}, expected 0x7f070095 x1")
    vtype, vdata, voff = fg_values[0]
    old_path = strings[vdata] if vtype == 0x03 and vdata < len(strings) else None
    if old_path != "res/drawable/ic_foreground.xml":
        raise BuildError(f"arsc drawable/ic_foreground path {old_path!r}, "
                         f"expected 'res/drawable/ic_foreground.xml'")
    new_path = "res/mipmap-xxxhdpi-v4/ic_launcher.png"
    if new_path not in strings:
        raise BuildError(f"arsc global pool lacks {new_path!r}")
    out = bytearray(data)
    struct.pack_into("<I", out, voff, strings.index(new_path))
    changed = [i for i in range(len(data)) if data[i] != out[i]]
    if len(changed) > 4 or len(out) != len(data):
        raise BuildError(f"arsc icon patch changed {len(changed)} bytes, expected <=4")
    # Re-parse: foreground now resolves to the PNG, ids unchanged.
    strings2, entries2 = _arsc_entries(bytes(out))
    _id2, values2 = entries2[("drawable", "ic_foreground")]
    assert strings2[values2[0][1]] == new_path
    assert entries2[("mipmap", "ic_launcher")][0] == 0x7F0E0000
    print(f"resources.arsc icon patch: drawable/ic_foreground (0x7f070095) "
          f"{old_path} -> {new_path} @offset {voff}; "
          f"{len(changed)} bytes changed, size unchanged ({len(out)}), "
          f"mipmap/ic_launcher id 0x7f0e0000 unchanged")
    return bytes(out)


RENAME_POOL = {
    "OpenCode CLI": "OpenCode",
    "OpenCode CLI Settings": "OpenCode Settings",
    "OpenCode CLI user": "OpenCode user",
    "Preferences for OpenCode CLI app": "Preferences for OpenCode app",
    "Run commands in OpenCode CLI environment":
        "Run commands in OpenCode environment",
    "execute arbitrary commands within OpenCode CLI environment and access files":
        "execute arbitrary commands within OpenCode environment and access files",
}


def patch_arsc_rename(data):
    """Rename the app OpenCode CLI -> OpenCode (v2.6.0) by shortening
    display strings in place in the arsc global string pool. Every new
    string is shorter than the old, so each slot keeps its offset, the
    pool count/order/size are unchanged, and no resource id moves.
    Sentence strings containing the old name are shortened the same
    way. Package/sharedUserId/cert are untouched (install-over)."""
    # Locate the global string pool chunk (first ResStringPool).
    o, size = _u16(data, 2), _u32(data, 4)
    pool_off = None
    while o + 8 <= size:
        t, _hs, sz = _u16(data, o), _u16(data, o + 2), _u32(data, o + 4)
        if sz <= 0:
            raise BuildError(f"resources.arsc chunk at {o} has size {sz}")
        if t == 0x0001:
            pool_off = o
            break
        o += sz
    if pool_off is None:
        raise BuildError("resources.arsc: no global string pool")
    strings, locations, _ = parse_string_pool(data, pool_off)
    out = bytearray(data)
    renamed = 0
    for i, old in enumerate(strings):
        new = RENAME_POOL.get(old)
        if new is None and "OpenCode CLI" in old:
            new = old.replace("OpenCode CLI", "OpenCode")
        if new is None or new == old:
            continue
        data_off, enc = locations[i]
        if enc != "utf-8":
            raise BuildError(f"arsc pool[{i}] encoding {enc}, expected utf-8")
        old_b, new_b = old.encode("utf-8"), new.encode("utf-8")
        if len(new_b) >= len(old_b):
            raise BuildError(f"rename {old!r} -> {new!r} is not shorter")
        if data[data_off:data_off + len(old_b)] != old_b:
            raise BuildError(f"arsc pool[{i}] bytes mismatch for {old!r}")
        # Length prefix sits before the data: utf-8 pool strings carry
        # char-length then byte-length, each 1 byte (<128) or 2 bytes.
        # Rewrite in the same prefix width; tail bytes past the new NUL
        # are unreachable because readers honour the length prefix.
        def prefix_width(n):
            return 1 if n < 128 else 2
        pw = prefix_width(len(old)) + prefix_width(len(old_b))
        start = data_off - pw
        def enc_len(n, width):
            if width == 1:
                if n >= 128:
                    raise BuildError("pool length prefix overflow")
                return bytes([n])
            return bytes([0x80 | (n >> 8), n & 0xFF])
        prefix = (enc_len(len(new), prefix_width(len(old)))
                  + enc_len(len(new_b), prefix_width(len(old_b))))
        out[start:start + pw] = prefix
        out[data_off:data_off + len(new_b)] = new_b
        out[data_off + len(new_b)] = 0
        renamed += 1
    if renamed < len(RENAME_POOL):
        raise BuildError(f"arsc rename patched {renamed} strings, "
                         f"expected at least {len(RENAME_POOL)}")
    # Re-parse: exact new label strings, same pool size, ids unchanged.
    strings2, entries2 = _arsc_entries(bytes(out))
    if len(strings2) != len(strings) or len(out) != len(data):
        raise BuildError("arsc rename changed pool count or file size")
    for old, new in RENAME_POOL.items():
        if new not in strings2 or old in strings2:
            raise BuildError(f"arsc rename verify failed for {old!r}")
    app_id, app_vals = entries2[("string", "application_name")]
    if app_id != 0x7F11003A or strings2[app_vals[0][1]] != "OpenCode":
        raise BuildError("application_name does not resolve to OpenCode")
    changed = sum(1 for a, b in zip(data, out) if a != b)
    print(f"resources.arsc rename: {renamed} display strings "
          f"OpenCode CLI -> OpenCode in place ({changed} bytes changed, "
          f"pool {len(strings)} strings, size unchanged, ids unchanged)")
    return bytes(out)


def patch_adaptive_icon(data, label):
    """Assert background/foreground/monochrome refs, then rename the
    monochrome element to foreground (same length, utf-8 pool) so
    themed-icon mode uses the normal icon instead of tinting the
    opaque avatar bitmap into a solid blob."""
    _strings, _loc, attrs = parse_axml_attrs(data)
    refs = {el: val for el, attr, vtype, val, _off, _raw in attrs
            if attr == "drawable" and vtype == 0x01}
    expect = {"background": 0x7F070098, "foreground": 0x7F070095,
              "monochrome": 0x7F070095}
    if refs != expect:
        raise BuildError(f"{label}: adaptive refs {refs}, expected {expect}")
    if data.count(b"monochrome") != 1:
        raise BuildError(f"{label}: 'monochrome' occurs "
                         f"{data.count(b'monochrome')}x, expected 1")
    out = data.replace(b"monochrome", b"foreground")
    _s2, _l2, attrs2 = parse_axml_attrs(out)
    elements = sorted(el for el, attr, _t, _v, _o, _r in attrs2 if attr == "drawable")
    assert elements == ["background", "foreground", "foreground"], elements
    changed = [i for i in range(len(data)) if data[i] != out[i]]
    print(f"{label}: refs background=@0x7f070098 foreground/monochrome="
          f"@0x7f070095 asserted; monochrome element renamed to foreground "
          f"({len(changed)} bytes changed, size unchanged)")
    return out


# ------------------------------------------------------------------- inputs
def png_dims(data):
    if len(data) < 24 or data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    return struct.unpack(">II", data[16:24])


def check_dex(data, label):
    if data[:4] != b"dex\n":
        raise BuildError(f"{label}: not a dex file")
    if _u32(data, 32) != len(data):
        raise BuildError(f"{label}: dex file_size field != actual size")
    if _u32(data, 8) != zlib.adler32(data[12:]) & 0xFFFFFFFF:
        raise BuildError(f"{label}: dex Adler-32 checksum mismatch")
    if data[12:32] != hashlib.sha1(data[32:]).digest():
        raise BuildError(f"{label}: dex SHA-1 signature mismatch")


def check_script(data, label):
    text = data.decode("utf-8", "replace")
    if "\r" in text:
        print(f"WARNING: {label} contains CRLF")
    r = subprocess.run(["bash", "-n"], input=text, capture_output=True, text=True)
    if r.returncode != 0:
        raise BuildError(f"{label}: bash -n failed: {r.stderr.strip()[:300]}")
    return text


def read_signing_passwords():
    """Parse store/key passwords from build.gradle. Values are returned
    for env-pass-through only and must never be printed by callers."""
    text = BUILD_GRADLE.read_text()
    def grab(name):
        m = re.search(rf"{name}\s*=?\s*['\"]([^'\"]+)['\"]", text)
        if not m:
            raise BuildError(f"{name} not found in {BUILD_GRADLE} "
                             f"(signing config changed? audit 01 HIGH-2)")
        return m.group(1)
    return grab("storePassword"), grab("keyPassword")


# --------------------------------------------------------------------- build
def assemble(base_path, replacements, unsigned_path, additions=None):
    """Copy base entries in order, preserving compression type/metadata,
    substituting replacement contents, dropping old signature entries.
    Additions (v2.6.0: Geist font assets only) are appended DEFLATED;
    they are new asset paths, so no resource id can move."""
    zin = zipfile.ZipFile(base_path)
    names = zin.namelist()
    missing = [n for n in replacements if n not in names]
    if missing:
        raise BuildError(f"replacement entries not present in base APK: {missing}")
    additions = additions or {}
    clash = [n for n in additions if n in names]
    if clash:
        raise BuildError(f"addition entries already present in base APK: {clash}")
    with zipfile.ZipFile(unsigned_path, "w") as zout:
        for info in zin.infolist():
            if info.filename in DROP_ENTRIES:
                continue
            data = replacements.get(info.filename)
            if data is None:
                data = zin.read(info.filename)
            zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
            zi.compress_type = info.compress_type
            zi.external_attr = info.external_attr
            zi.internal_attr = info.internal_attr
            zi.create_system = info.create_system
            zi.comment = info.comment
            # extra intentionally dropped: zipalign re-adds alignment padding.
            zout.writestr(zi, data)
        for name in sorted(additions):
            zi = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = 0o644 << 16
            zout.writestr(zi, additions[name])
    return names


def entry_map(apk_path):
    z = zipfile.ZipFile(apk_path)
    return z.namelist(), {
        i.filename: (hashlib.sha256(z.read(i.filename)).hexdigest(),
                     i.compress_type)
        for i in z.infolist()}


def cert_of(apk_path):
    rc, out = run([str(BT / "apksigner"), "verify", "--verbose",
                   "--print-certs", str(apk_path)], echo=False)
    m = re.search(r"certificate SHA-256 digest: ([0-9a-f]+)", out)
    return rc, out, (m.group(1) if m else None)


def self_verify(out_path, base_path, strict_assets, allow_classes8=False):
    """Run every gate; return list of failure strings (empty = PASS)."""
    fails = []

    def gate(label, cond, extra=""):
        print(f"  {'ok  ' if cond else 'FAIL'} {label}" + (f"  [{extra}]" if extra else ""))
        if not cond:
            fails.append(label)
        return cond

    print("== self-verify: tests/test_v222_gates.py ==")
    cmd = [sys.executable, str(ROOT / "tests/test_v222_gates.py"), str(out_path),
           "--baseline", str(base_path), "--expect-version", VERSION_NAME_NEW]
    if strict_assets:
        cmd.append("--strict-assets")
    if allow_classes8:
        cmd.append("--allow-classes8")
    rc, _ = run(cmd)
    gate("test_v222_gates.py PASS", rc == 0, f"exit {rc}")

    print("== self-verify: verify_apk.py (R-id cross-check) ==")
    verify_cmd = [sys.executable, str(ROOT / "verify_apk.py"), str(out_path),
                  VERSION_NAME_NEW, "--base", str(base_path)]
    if allow_classes8:
        verify_cmd.append("--allow-classes8")
    rc, out = run(verify_cmd)
    m = re.search(r"R scalar fields checked: match=(\d+) mismatch=(\d+)", out)
    gate("verify_apk.py PASS", rc == 0, f"exit {rc}")
    gate("R-id cross-check 0 mismatches",
         bool(m) and int(m.group(1)) > 0 and int(m.group(2)) == 0,
         m.group(0) if m else "no R-check line in output")

    print("== self-verify: signature / cert / badging / entry diff ==")
    rc, sig_out, cert = cert_of(out_path)
    _brc, _bout, base_cert = cert_of(base_path)
    gate("apksigner verify PASS", rc == 0)
    for scheme in ("v1", "v2", "v3"):
        gate(f"{scheme} scheme verified",
             bool(re.search(rf"Verified using {scheme} scheme.*: true", sig_out)))
    gate("cert SHA-256 equals v2.1.0 base cert",
         cert is not None and cert == base_cert,
         f"out={str(cert)[:16]}… base={str(base_cert)[:16]}…")

    rc, badging = run([str(BT / "aapt2"), "dump", "badging", str(out_path)],
                      echo=False)
    first = badging.splitlines()[0] if badging else ""
    gate("badging versionCode=2601 versionName=2.6.1",
         "versionCode='2601'" in first and "versionName='2.6.1'" in first, first)
    gate("application label is OpenCode (renamed, not OpenCode CLI)",
         "application-label:'OpenCode'" in badging
         and "application-label:'OpenCode CLI'" not in badging)
    gate("not debuggable", "application-debuggable" not in badging)

    base_names, base_map = entry_map(base_path)
    out_names, out_map = entry_map(out_path)
    changed = sorted(n for n in out_map
                     if n in base_map and out_map[n][0] != base_map[n][0])
    added = sorted(set(out_map) - set(base_map))
    removed = sorted(set(base_map) - set(out_map))
    print(f"  entry diff vs base: changed={changed}")
    print(f"                      added={added} removed={removed}")
    allowed_changed = ALLOWED_CHANGED | ({"classes8.dex"}
                                         if allow_classes8 else set())
    gate("changed entries within whitelist",
         set(changed) <= allowed_changed,
         f"unexpected={sorted(set(changed) - allowed_changed)}")
    gate("added entries within whitelist", set(added) <= ALLOWED_ADDED,
         f"unexpected={sorted(set(added) - ALLOWED_ADDED)}")
    gate("removed entries within whitelist", set(removed) <= ALLOWED_REMOVED,
         f"unexpected={sorted(set(removed) - ALLOWED_REMOVED)}")
    comp_diff = [n for n in out_map if n in base_map
                 and out_map[n][1] != base_map[n][1]]
    gate("compression type preserved per entry", not comp_diff, str(comp_diff))
    common_base = [n for n in base_names if n in out_map]
    common_out = [n for n in out_names if n in base_map]
    gate("relative entry order preserved", common_base == common_out)
    return fails


def main(argv=None):
    ap = argparse.ArgumentParser(description="Surgical v2.6.0 APK build (see module docstring)")
    ap.add_argument("--classes7", default=None,
                    help="classes7.dex file (default: extract from v2.2.1 APK)")
    ap.add_argument("--classes8", default=None,
                    help="classes8.dex file (touch work); whitelists and "
                         "verifies the classes8.dex replacement")
    ap.add_argument("--run-sh", default=None,
                    help="run.sh (default: source tree asset)")
    ap.add_argument("--inside-sh", default=None,
                    help="inside.sh (default: source tree asset)")
    ap.add_argument("--out", default=None,
                    help="output APK (default: dist/OpenCode-v2.6.1-arm64.apk)")
    ap.add_argument("--base", default=str(DEFAULT_BASE), help="base APK (v2.1.0)")
    ap.add_argument("--icon-apk", default=None,
                    help="APK to take the 10 mipmap PNGs from "
                         "(default: source tree res/mipmap-*)")
    ap.add_argument("--no-icons", action="store_true", help="keep base mipmap PNGs")
    ap.add_argument("--strict-assets", action="store_true",
                    help="pass --strict-assets to the gate suite")
    ap.add_argument("--keep-intermediates", action="store_true",
                    help="keep unsigned/aligned APKs next to the output")
    args = ap.parse_args(argv)

    base_path = pathlib.Path(args.base).expanduser()
    icon_path = (pathlib.Path(args.icon_apk).expanduser()
                 if args.icon_apk else None)
    out_path = (pathlib.Path(args.out).expanduser() if args.out
                else ROOT / "dist/OpenCode-v2.6.1-arm64.apk")
    if not out_path.is_absolute():
        out_path = (pathlib.Path.cwd() / out_path).resolve()
    for p, label in ((base_path, "base APK"), (KEYSTORE, "keystore"),
                     (BT / "zipalign", "zipalign"), (BT / "apksigner", "apksigner"),
                     (BT / "aapt2", "aapt2")):
        if not p.exists():
            raise BuildError(f"{label} not found: {p}")

    base_hash = sha256_file(base_path)
    print(f"base: {base_path} sha256={base_hash}")
    if base_path.resolve() == DEFAULT_BASE.resolve() and base_hash != BASE_SHA256:
        raise BuildError("base APK sha256 != audited v2.1.0 hash - refusing to build")
    if base_hash != BASE_SHA256:
        print("WARNING: base is not the audited v2.1.0 APK")

    # --- gather replacement contents
    if args.classes7:
        classes7 = pathlib.Path(args.classes7).expanduser().read_bytes()
        classes7_src = args.classes7
    else:
        with zipfile.ZipFile(icon_path or DEFAULT_ICON_APK) as z:
            classes7 = z.read("classes7.dex")
        classes7_src = f"{(icon_path or DEFAULT_ICON_APK).name}:classes7.dex"
    check_dex(classes7, "classes7.dex")
    print(f"classes7.dex: {len(classes7)} B from {classes7_src} "
          f"sha256={sha256_bytes(classes7)[:16]}…")

    classes8 = None
    if args.classes8:
        classes8 = pathlib.Path(args.classes8).expanduser().read_bytes()
        check_dex(classes8, "classes8.dex")
        print(f"classes8.dex: {len(classes8)} B from {args.classes8} "
              f"sha256={sha256_bytes(classes8)[:16]}…")
        # Pre-assembly gate: duplicates vs every other shipped dex
        # (base dex except replaced classes7/classes8, plus new
        # classes7), R refs subset of base R set, no inlined 0x7f.
        other_classes = set(verify_apk.dex_r_fields(classes7)[1])
        base_r_fields = set()
        with zipfile.ZipFile(base_path) as zb:
            for n in zb.namelist():
                if not re.fullmatch(r"classes\d*\.dex", n):
                    continue
                r_fields, dex_classes = verify_apk.dex_r_fields(zb.read(n))
                base_r_fields.update(r_fields)
                if n not in ("classes7.dex", "classes8.dex"):
                    other_classes.update(dex_classes)
        violations = verify_apk.classes8_violations(
            classes8, other_classes, base_r_fields)
        if violations:
            raise BuildError("classes8.dex rejected: " + "; ".join(violations))
        print("classes8.dex checks: no duplicate classes, R refs subset "
              "of base R set, no inlined 0x7f constants")

    run_path = pathlib.Path(args.run_sh).expanduser() if args.run_sh else SRC_ASSETS / "run.sh"
    inside_path = pathlib.Path(args.inside_sh).expanduser() if args.inside_sh else SRC_ASSETS / "inside.sh"
    run_sh, inside_sh = run_path.read_bytes(), inside_path.read_bytes()
    run_text = check_script(run_sh, f"run.sh ({run_path})")
    check_script(inside_sh, f"inside.sh ({inside_path})")
    m = re.search(r'APP_VERSION="([^"]+)"', run_text)
    print(f"run.sh: {len(run_sh)} B from {run_path} APP_VERSION={m.group(1) if m else '?'}")
    print(f"inside.sh: {len(inside_sh)} B from {inside_path}")
    if not m or m.group(1) != VERSION_NAME_NEW:
        print(f"WARNING: APP_VERSION != {VERSION_NAME_NEW}; gate F will FAIL "
              f"until the source scripts are bumped (not patched here)")

    replacements = {"classes7.dex": classes7,
                    "assets/opencode/run.sh": run_sh,
                    "assets/opencode/inside.sh": inside_sh}
    if classes8 is not None:
        replacements["classes8.dex"] = classes8

    with zipfile.ZipFile(base_path) as zbase:
        replacements["AndroidManifest.xml"] = patch_manifest(
            zbase.read("AndroidManifest.xml"))
        base_dims = {n: png_dims(zbase.read(n)) for n in MIPMAPS if n in zbase.namelist()}
        if not args.no_icons:
            # Adaptive icon: foreground bitmap via arsc repoint (see
            # patch_arsc_icon); monochrome element renamed away.
            replacements["resources.arsc"] = patch_arsc_rename(
                patch_arsc_icon(zbase.read("resources.arsc")))
            for n in ADAPTIVE_ICONS:
                replacements[n] = patch_adaptive_icon(zbase.read(n), n)
    if not args.no_icons:
        replaced, skipped = [], []
        if icon_path is not None:
            with zipfile.ZipFile(icon_path) as zicon:
                for n in MIPMAPS:
                    if n not in zicon.namelist() or n not in base_dims:
                        skipped.append(f"{n} (missing)")
                        continue
                    data = zicon.read(n)
                    if png_dims(data) != base_dims[n]:
                        skipped.append(f"{n} (dims {png_dims(data)} != base {base_dims[n]})")
                        continue
                    replacements[n] = data
                    replaced.append(n)
            print(f"mipmap PNGs from {icon_path.name}: replaced {len(replaced)}/10"
                  + (f", skipped {skipped}" if skipped else ""))
        else:
            # Source tree is the icon of record (official OpenCode
            # avatar, icon/README.md): all 10, exact base dims, or fail
            # loudly instead of silently shipping the old icon.
            for n in MIPMAPS:
                density = n.split("/")[1].removeprefix("mipmap-").removesuffix("-v4")
                src = SRC_RES / f"mipmap-{density}" / pathlib.Path(n).name
                if not src.exists():
                    raise BuildError(f"icon PNG missing: {src}")
                data = src.read_bytes()
                if png_dims(data) != base_dims.get(n):
                    raise BuildError(f"icon PNG {src}: dims {png_dims(data)} "
                                     f"!= base {base_dims.get(n)}")
                replacements[n] = data
                replaced.append(n)
            print(f"mipmap PNGs from source tree {SRC_RES}: "
                  f"replaced {len(replaced)}/10 (dims verified vs base)")

    # --- assemble -> zipalign -> sign (never zipalign after signing)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    store_pw, key_pw = read_signing_passwords()
    # Intermediates (~76 MB) go under dist/ on the workspace disk, never
    # /tmp (small tmpfs here) and never next to a possibly-tmpfs --out.
    tmp_parent = ROOT / "dist"
    tmp_parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".oc-v222-", dir=tmp_parent) as td:
        unsigned = pathlib.Path(td) / "unsigned.apk"
        aligned = pathlib.Path(td) / "aligned.apk"
        # Geist fonts for the loading screen (OFL, assets only).
        additions = {}
        for name in FONT_ASSETS:
            src = ROOT / "termux-app/app/src/main" / name
            if not src.exists():
                raise BuildError(f"font asset missing: {src}")
            data = src.read_bytes()
            if name.endswith(".ttf") and data[:4] not in (
                    b"\x00\x01\x00\x00", b"true", b"OTTO"):
                raise BuildError(f"font asset {src} is not a TTF/OTF")
            additions[name] = data
        print(f"font assets: {[(n, len(d)) for n, d in sorted(additions.items())]}")
        assemble(base_path, replacements, unsigned, additions)
        print(f"assembled unsigned: {unsigned.stat().st_size} B")
        rc, _ = run([str(BT / "zipalign"), "-f", "-p", "4",
                     str(unsigned), str(aligned)])
        if rc != 0:
            raise BuildError(f"zipalign failed (exit {rc})")
        rc, _ = run([str(BT / "zipalign"), "-c", "-p", "4", str(aligned)])
        if rc != 0:
            raise BuildError("zipalign -c check failed on aligned APK")
        env = tool_env({"OC_KS_PASS": store_pw, "OC_KEY_PASS": key_pw})
        rc, _ = run([str(BT / "apksigner"), "sign",
                     "--ks", str(KEYSTORE), "--ks-key-alias", KEY_ALIAS,
                     "--ks-pass", "env:OC_KS_PASS",
                     "--key-pass", "env:OC_KEY_PASS",
                     "--v1-signing-enabled", "true",
                     "--v2-signing-enabled", "true",
                     "--v3-signing-enabled", "true",
                     "--out", str(out_path), str(aligned)],
                    env=env, secrets=(store_pw, key_pw))
        if rc != 0:
            out_path.unlink(missing_ok=True)  # never leave a partial APK
            raise BuildError(f"apksigner sign failed (exit {rc})")
        if args.keep_intermediates:
            for src, suffix in ((unsigned, ".unsigned.apk"), (aligned, ".aligned.apk")):
                dst = out_path.with_suffix(suffix)
                dst.write_bytes(src.read_bytes())
                print(f"kept intermediate: {dst}")
    # apksigner may drop a .idsig sidecar; it is not part of the deliverable.
    idsig = pathlib.Path(str(out_path) + ".idsig")
    if idsig.exists():
        idsig.unlink()

    size = out_path.stat().st_size
    print(f"\nbuilt: {out_path} ({size} B) sha256={sha256_file(out_path)}")

    fails = self_verify(out_path, base_path, args.strict_assets,
                        allow_classes8=classes8 is not None)
    print(f"\n{'BUILD OK - all gates PASS' if not fails else 'BUILD PRODUCED BUT GATES FAILED: ' + '; '.join(fails)}")
    print(f"output: {out_path} ({size} B)")
    return 0 if not fails else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BuildError as e:
        print(f"BUILD ERROR: {e}", file=sys.stderr)
        sys.exit(2)
