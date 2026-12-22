#!/usr/bin/env python3
"""v2.2.2 release gates for OpenCode CLI APK. Pure stdlib, no device, no SDK.

Why this file exists: v2.2.1 passed all 45 shell tests in run_tests.py and
still would not open. The APK was relinked with aapt2 (resources.arsc ids
shifted) while the dex R classes / inlined constants kept v2.1.0 ids.
Nothing in the old suite ever opened the APK. These gates do.

Usage:
  python3 tests/test_v222_gates.py <candidate.apk> [--baseline <known-good.apk>]
      [--expect-version X.Y.Z] [--strict-assets] [--sim] [--allow-removed GLOB]...
      [--allow-classes8]

--allow-classes8 (touch work): classes8.dex may differ from baseline,
but must pass duplicate-class / R-refs-subset-of-baseline /
no-inlined-0x7f-constants checks. Without it, any dex change beyond
classes7.dex vs baseline is a FAIL.

Defaults: baseline = ~/workspace/your_files/OpenCode-CLI-v2.1.0-arm64.apk
if it exists and is not the candidate itself.

Gate groups:
  A. APK structure   zip integrity, duplicate entries, dex sequence,
                     stored-entry alignment (4B, .so 4096B), arsc/raw stored
  B. Manifest        binary AXML parse: package/version/sdk/permissions,
                     component classes exist in dex, resource refs resolve
  C. resources.arsc  parse: package id/name, per-type entry index starts at 0
                     (a shifted table is the v2.2.1 killer), name->id map
  D. Dex R classes   every R$<type>.<name> int constant must resolve in arsc
                     to an entry of the same type and name ('.'->'_');
                     R$styleable ints/arrays must at least exist.
                     Duplicate class definitions across dex = FAIL.
  E. Baseline diff   signing cert identical (APK Sig Block v2 DER scan),
                     package identical, versionCode increases,
                     every baseline (type,name)->id preserved exactly,
                     removed entries only from a whitelist,
                     lib/*.so unchanged, mass res/*.xml change = relink FAIL
  F. Scripts in APK  bash -n on assets, APP_VERSION == manifest versionName,
                     no curl|bash, public-IP/Tor system fully removed
                     (v2.3.0: no NEWNYM/providers/proxy generation,
                     direct connection, removed-commands card;
                     v2.5.0 auto-pair: managed service on
                     127.0.0.1:4096, fresh pair code ->
                     web-pair-url (#pair=CODE, 0600, vault-excluded)
                     then web-ready; fallback serve + ?password=,
                     password excluded from vault, oc cli = TUI,
                     Web stage label + old CLI label maps),
                     dead-tmux-pane handling present if remain-on-exit is set.
                     --strict-assets also requires assets == source tree.
  G. Simulation      (--sim, opt-in) adversarial sandbox runs of the SOURCE
                     scripts with stubbed commands. These encode the
                     v2.2.2 must-fix behaviours; they FAIL on v2.2.1 source
                     by design and must pass before shipping v2.2.2.

Exit code 0 only if no FAIL. WARN never blocks.
"""
import argparse, collections, fnmatch, hashlib, os, pathlib, re, struct
import subprocess, sys, tempfile, zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
import verify_apk  # shared classes8 dex checks (pure stdlib parsing)
SRC_RUN = ROOT / "termux-app/app/src/main/assets/opencode/run.sh"
SRC_INSIDE = ROOT / "termux-app/app/src/main/assets/opencode/inside.sh"
DEFAULT_BASELINE = pathlib.Path.home() / "workspace/your_files/OpenCode-CLI-v2.1.0-arm64.apk"

passed = failed = warned = 0
def ok(name, extra=""):
    global passed; passed += 1; print(f"  ok   {name}" + (f"  [{extra}]" if extra else ""))
def fail(name, extra=""):
    global failed; failed += 1; print(f"  FAIL {name}" + (f"  [{extra}]" if extra else ""))
def warn(name, extra=""):
    global warned; warned += 1; print(f"  warn {name}" + (f"  [{extra}]" if extra else ""))
def check(name, cond, extra=""):
    (ok if cond else fail)(name, extra); return bool(cond)

def u16(b, o): return struct.unpack_from("<H", b, o)[0]
def u32(b, o): return struct.unpack_from("<I", b, o)[0]

# ---------------------------------------------------------------- string pool
def parse_string_pool(b, o):
    """ResStringPool at offset o -> (list[str], chunk_size). UTF-8 + UTF-16."""
    _typ, hs, size = u16(b, o), u16(b, o + 2), u32(b, o + 4)
    count, _style, flags, strings_start, _styles = struct.unpack_from("<IIIII", b, o + 8)
    utf8 = bool(flags & 0x100)
    out = []
    for i in range(count):
        p = o + strings_start + u32(b, o + hs + 4 * i)
        if utf8:
            def rd(p):
                v = b[p]
                return (((v & 0x7F) << 8) | b[p + 1], p + 2) if v & 0x80 else (v, p + 1)
            _chars, p = rd(p); n, p = rd(p)
            out.append(b[p:p + n].decode("utf-8", "replace"))
        else:
            n = u16(b, p); p += 2
            if n & 0x8000:
                n = ((n & 0x7FFF) << 16) | u16(b, p); p += 2
            out.append(b[p:p + 2 * n].decode("utf-16-le", "replace"))
    return out, size

# ---------------------------------------------------------------- resources.arsc
def parse_arsc(data):
    """-> dict with entries {id:(type,key)}, by_name {(type,key):id},
    type_ranges {type:(min_idx,max_idx,count)}, package_id, package_name."""
    _typ, hs, size = u16(data, 0), u16(data, 2), u32(data, 4)
    entries, by_name, conflicts = {}, {}, []
    pkg_id = pkg_name = None
    o = hs
    while o + 8 <= size:
        t, h, sz = u16(data, o), u16(data, o + 2), u32(data, o + 4)
        if sz <= 0: break
        if t == 0x0200:  # ResTable_package
            pkg_id = u32(data, o + 8)
            pkg_name = data[o + 12:o + 12 + 256].decode("utf-16-le", "replace").split("\0")[0]
            type_names, _ = parse_string_pool(data, o + u32(data, o + 268))
            key_names, _ = parse_string_pool(data, o + u32(data, o + 276))
            po, pend = o + h, o + sz
            while po + 8 <= pend:
                pt, ph, psz = u16(data, po), u16(data, po + 2), u32(data, po + 4)
                if psz <= 0: break
                if pt == 0x0201:  # ResTable_type (one config of one type)
                    tid = data[po + 8]
                    entry_count, entries_start = u32(data, po + 12), u32(data, po + 16)
                    tname = type_names[tid - 1] if 1 <= tid <= len(type_names) else f"type{tid}"
                    for idx in range(entry_count):
                        off = u32(data, po + ph + 4 * idx)
                        if off == 0xFFFFFFFF: continue
                        eo = po + entries_start + off
                        key = u32(data, eo + 4)
                        kname = key_names[key] if key < len(key_names) else f"key{key}"
                        rid = (pkg_id << 24) | (tid << 16) | idx
                        prev = entries.get(rid)
                        if prev is not None and prev != (tname, kname):
                            conflicts.append((hex(rid), prev, (tname, kname)))
                        entries[rid] = (tname, kname)
                        prev_id = by_name.get((tname, kname))
                        if prev_id is not None and prev_id != rid:
                            conflicts.append(((tname, kname), hex(prev_id), hex(rid)))
                        by_name[(tname, kname)] = rid
                po += psz
        o += sz
    ranges = {}
    per_type = collections.defaultdict(list)
    for rid, (tname, _k) in entries.items():
        per_type[tname].append(rid & 0xFFFF)
    for tname, idxs in per_type.items():
        ranges[tname] = (min(idxs), max(idxs), len(idxs))
    return {"entries": entries, "by_name": by_name, "ranges": ranges,
            "package_id": pkg_id, "package_name": pkg_name, "conflicts": conflicts}

# ---------------------------------------------------------------- binary AXML
def parse_axml(data):
    """-> (elements, resource_refs). elements: [{name, attrs:{name:(kind,value)}}]
    kind: 'string' | 'int' | 'bool' | 'ref' | 'typeXX'."""
    strings, elements, refs = [], [], []
    o, size = u16(data, 2), u32(data, 4)  # headerSize, total size
    while o + 8 <= size:
        t, h, sz = u16(data, o), u16(data, o + 2), u32(data, o + 4)
        if sz <= 0: break
        if t == 0x0001:  # string pool
            strings, _ = parse_string_pool(data, o)
        elif t == 0x0102:  # start element
            def s(idx): return strings[idx] if 0 <= idx < len(strings) else f"#{idx}"
            name = s(u32(data, o + 20))
            attr_start, attr_size, attr_count = u16(data, o + 24), u16(data, o + 26), u16(data, o + 28)
            attrs = {}
            for i in range(attr_count):
                ao = o + 16 + attr_start + i * attr_size
                aname, raw = s(u32(data, ao + 4)), u32(data, ao + 8)
                vtype, vdata = data[ao + 15], u32(data, ao + 16)
                if vtype == 0x03:   val = ("string", s(vdata))
                elif vtype == 0x01: val = ("ref", vdata); refs.append(vdata)
                elif vtype == 0x12: val = ("bool", bool(vdata))
                elif vtype in (0x10, 0x11): val = ("int", vdata)
                elif raw != 0xFFFFFFFF: val = ("string", s(raw))
                else: val = (f"type{vtype:02x}", vdata)
                attrs[aname] = val
            elements.append({"name": name, "attrs": attrs})
        o += sz
    return elements, refs

# ---------------------------------------------------------------- dex
def _uleb(b, o):
    r = s = 0
    while True:
        v = b[o]; o += 1; r |= (v & 0x7F) << s
        if not v & 0x80: return r, o
        s += 7

def parse_dex(data):
    """-> (class_descriptors:set, r_fields:[(class,field_name,value)])"""
    if data[:4] != b"dex\n":
        raise ValueError("not a dex file")
    str_sz, str_off = u32(data, 56), u32(data, 60)
    type_sz, type_off = u32(data, 64), u32(data, 68)
    field_sz, field_off = u32(data, 80), u32(data, 84)
    class_sz, class_off = u32(data, 96), u32(data, 100)
    strings = []
    for i in range(str_sz):
        o = u32(data, str_off + 4 * i)
        _n, o = _uleb(data, o)
        strings.append(data[o:data.index(b"\0", o)].decode("utf-8", "replace"))
    types = [strings[u32(data, type_off + 4 * i)] for i in range(type_sz)]
    fields = []
    for i in range(field_sz):
        cls, _typ, nm = struct.unpack_from("<HHI", data, field_off + 8 * i)
        fields.append((types[cls], strings[nm]))

    def enc_val(o):
        hdr = data[o]; o += 1
        t, arg = hdr & 0x1F, hdr >> 5
        if t == 0x1C:  # array
            n, o = _uleb(data, o); vals = []
            for _ in range(n):
                v, o = enc_val(o); vals.append(v)
            return vals, o
        if t == 0x00: return None, o
        if t == 0x1F: return bool(arg), o
        n = arg + 1
        v = int.from_bytes(data[o:o + n], "little")
        if t == 0x04 and data[o + n - 1] & 0x80:  # signed int
            v -= 1 << (8 * n)
        return v, o + n

    classes, r_fields = set(), []
    for i in range(class_sz):
        cls, _acc, _sup, _iface, _src, _annot, class_data, static_vals = \
            struct.unpack_from("<IIIIIIII", data, class_off + 32 * i)
        desc = types[cls]
        classes.add(desc)
        if "/R$" not in desc or class_data == 0:
            continue
        o = class_data
        n_static, o = _uleb(data, o)
        _ni, o = _uleb(data, o); _nd, o = _uleb(data, o); _nv, o = _uleb(data, o)
        sfields, idx = [], 0
        for _ in range(n_static):
            diff, o = _uleb(data, o); _accf, o = _uleb(data, o)
            idx += diff; sfields.append(fields[idx])
        vals = []
        if static_vals:
            n, o = _uleb(data, static_vals)
            for _ in range(n):
                v, o = enc_val(o); vals.append(v)
        for j, (_c, fname) in enumerate(sfields):
            r_fields.append((desc, fname, vals[j] if j < len(vals) else None))
    return classes, r_fields

# ---------------------------------------------------------------- signing cert
def signing_cert_sha256(apk_bytes):
    """SHA-256 of the v2 signing certificate, or None. Scans the APK signing
    block for the X.509 DER (validated by its own length field); matches
    `apksigner verify --print-certs` output on v2.1.0/v2.2.1."""
    eocd = apk_bytes.rfind(b"PK\x05\x06")
    if eocd < 0: return None
    cd_off = u32(apk_bytes, eocd + 16)
    if cd_off < 24 or apk_bytes[cd_off - 16:cd_off] != b"APK Sig Block 42":
        return None
    block_size = struct.unpack_from("<Q", apk_bytes, cd_off - 24)[0]
    start = cd_off - (block_size + 8)
    o = start + 8
    while o + 12 <= cd_off - 24:
        ln = struct.unpack_from("<Q", apk_bytes, o)[0]
        pid = u32(apk_bytes, o + 8)
        if pid == 0x7109871A:  # v2
            val = apk_bytes[o + 12:o + 8 + ln]
            for m in re.finditer(rb"\x30\x82(..)\x30\x82(..)\xa0\x03\x02\x01\x02", val, re.S):
                total = struct.unpack(">H", m.group(1))[0] + 4
                cert = val[m.start():m.start() + total]
                if len(cert) == total:
                    return hashlib.sha256(cert).hexdigest()
        o += 8 + ln
    return None

def load_apk(path):
    raw = pathlib.Path(path).read_bytes()
    z = zipfile.ZipFile(path)
    arsc = parse_arsc(z.read("resources.arsc"))
    elements, refs = parse_axml(z.read("AndroidManifest.xml"))
    manifest = {}
    components, permissions = [], []
    for el in elements:
        a = el["attrs"]
        if el["name"] == "manifest":
            manifest = {k: v[1] for k, v in a.items()}
        elif el["name"] == "uses-sdk":
            manifest["minSdk"] = a.get("minSdkVersion", (None, None))[1]
            manifest["targetSdk"] = a.get("targetSdkVersion", (None, None))[1]
        elif el["name"] == "activity-alias":
            # alias name is not a class; targetActivity is
            if "targetActivity" in a: components.append(a["targetActivity"][1])
        elif el["name"] in ("activity", "service", "receiver", "provider"):
            if "name" in a: components.append(a["name"][1])
        elif el["name"] == "uses-permission":
            if "name" in a: permissions.append(a["name"][1])
    dex_names = sorted((n for n in z.namelist() if re.fullmatch(r"classes\d*\.dex", n)),
                       key=lambda n: int(re.search(r"(\d*)", n[7:]).group(1) or 1))
    all_classes, r_fields, dup_classes = set(), [], []
    dex_bytes, dex_classes = {}, {}
    for dn in dex_names:
        dex_bytes[dn] = z.read(dn)
        classes, rf = parse_dex(dex_bytes[dn])
        dex_classes[dn] = classes
        dup_classes += sorted(all_classes & classes)
        all_classes |= classes
        r_fields += [(dn,) + f for f in rf]
    return {"path": str(path), "raw": raw, "zip": z, "arsc": arsc,
            "manifest": manifest, "components": components,
            "permissions": permissions, "manifest_refs": refs,
            "dex_names": dex_names, "classes": all_classes,
            "dex_bytes": dex_bytes, "dex_classes": dex_classes,
            "r_fields": r_fields, "dup_classes": dup_classes,
            "cert": signing_cert_sha256(raw)}

# ---------------------------------------------------------------- gate groups
def gate_structure(apk):
    print("== A. APK structure ==")
    z, names = apk["zip"], apk["zip"].namelist()
    check("zip readable, entries present", len(names) > 100, f"{len(names)} entries")
    dups = [n for n, c in collections.Counter(names).items() if c > 1]
    check("no duplicate zip entries", not dups, str(dups[:5]))
    for req in ("AndroidManifest.xml", "resources.arsc", "classes.dex",
                "assets/opencode/run.sh", "assets/opencode/inside.sh"):
        check(f"has {req}", req in names)
    expect_dex = ["classes.dex"] + [f"classes{i}.dex" for i in range(2, len(apk["dex_names"]) + 1)]
    check("dex sequence contiguous", apk["dex_names"] == expect_dex, str(apk["dex_names"]))
    bad_align, deflated_raw = [], []
    for info in z.infolist():
        if info.compress_type == zipfile.ZIP_STORED:
            o = info.header_offset
            nlen, elen = struct.unpack_from("<HH", apk["raw"], o + 26)
            data_off = o + 30 + nlen + elen
            align = 4096 if info.filename.endswith(".so") else 4
            if data_off % align:
                bad_align.append((info.filename, data_off, align))
        if (info.filename.startswith("res/raw/")
                and info.filename.rsplit(".", 1)[-1] in ("ogg", "mp3", "wav", "mp4", "m4a")
                and info.compress_type != zipfile.ZIP_STORED):
            deflated_raw.append(info.filename)  # MediaPlayer needs stored media
    check("stored entries aligned (4B / .so 4096B)", not bad_align, str(bad_align[:5]))
    check("res/raw media stored, not deflated", not deflated_raw, str(deflated_raw))
    arsc_info = z.getinfo("resources.arsc")
    check("resources.arsc stored", arsc_info.compress_type == zipfile.ZIP_STORED)
    libs = [n for n in names if n.startswith("lib/")]
    check("native libs present (arm64)", any("arm64" in n for n in libs), str(libs))

def gate_manifest(apk, expect_version):
    print("== B. Manifest ==")
    m = apk["manifest"]
    check("package == com.termux", m.get("package") == "com.termux", str(m.get("package")))
    check("versionCode present", isinstance(m.get("versionCode"), int), str(m.get("versionCode")))
    check("versionName present", bool(m.get("versionName")), str(m.get("versionName")))
    if expect_version:
        check(f"versionName == {expect_version}", m.get("versionName") == expect_version,
              str(m.get("versionName")))
    check("minSdk <= 21 (S21 FE / old devices)", (m.get("minSdk") or 999) <= 21, str(m.get("minSdk")))
    check("INTERNET permission", "android.permission.INTERNET" in apk["permissions"])
    pkg = m.get("package", "")
    missing = []
    for comp in apk["components"]:
        fq = comp if comp.startswith(pkg) else (pkg + comp if comp.startswith(".") else comp)
        if f"L{fq.replace('.', '/')};" not in apk["classes"]:
            missing.append(comp)
    check("all manifest components exist in dex", not missing,
          f"{len(apk['components'])} components, missing={missing[:5]}")
    entries = apk["arsc"]["entries"]
    bad_refs = [hex(r) for r in apk["manifest_refs"]
                if (r >> 24) == 0x7F and r not in entries]
    check("manifest @resource refs resolve in arsc", not bad_refs,
          f"{len(apk['manifest_refs'])} refs, bad={bad_refs[:5]}")

def gate_arsc(apk):
    print("== C. resources.arsc ==")
    a = apk["arsc"]
    check("package id 0x7f", a["package_id"] == 0x7F, hex(a["package_id"] or 0))
    check("arsc package name == manifest package",
          a["package_name"] == apk["manifest"].get("package"), str(a["package_name"]))
    check("no id/name conflicts across configs", not a["conflicts"], str(a["conflicts"][:3]))
    shifted = {t: r for t, r in sorted(a["ranges"].items()) if r[0] != 0}
    check("every type's entry index starts at 0 (no relink shift)", not shifted,
          "; ".join(f"{t}: min=0x{r[0]:x} count={r[2]}" for t, r in shifted.items()) or
          f"{len(a['entries'])} entries, {len(a['ranges'])} types")

def gate_dex_r(apk):
    print("== D. Dex R classes vs arsc (the v2.2.1 killer) ==")
    entries = apk["arsc"]["entries"]
    total = mism = 0
    examples, per_dex = [], collections.Counter()
    for dex, desc, fname, val in apk["r_fields"]:
        rtype = desc.split("/R$")[-1].rstrip(";")
        values = val if isinstance(val, list) else [val]
        for v in values:
            if not isinstance(v, int) or (v >> 24) != 0x7F:
                continue
            total += 1
            ent = entries.get(v)
            if ent is None:
                mism += 1; per_dex[dex] += 1
                if len(examples) < 6:
                    examples.append(f"{desc}.{fname}={v:#010x} MISSING in arsc")
            elif rtype == "styleable":
                pass  # styleable int fields hold attr ids; existence is enough
            elif ent[0] != rtype or ent[1].replace(".", "_") != fname:
                mism += 1; per_dex[dex] += 1
                if len(examples) < 6:
                    examples.append(f"{desc}.{fname}={v:#010x} -> arsc {ent[0]}/{ent[1]}")
    check("R constants resolve to same type+name in arsc", mism == 0,
          f"{total} R values checked, {mism} mismatched"
          + (f", per-dex={dict(per_dex)}; " + "; ".join(examples) if mism else ""))
    check("no duplicate class definitions across dex", not apk["dup_classes"],
          str(apk["dup_classes"][:5]))
    check("dex class count sane", len(apk["classes"]) > 1000, str(len(apk["classes"])))
    # v2.4.0: WebView overlay lives in classes7 (TermuxActivity +
    # inner classes); it must not leak into another dex.
    c7 = apk["dex_classes"].get("classes7.dex", set())
    web_inner = {c for c in c7 if "OpenCodeWeb" in c}
    check("classes7: WebView inner classes present",
          any(c.endswith("TermuxActivity$OpenCodeWebViewClient;") for c in c7)
          and any(c.endswith("TermuxActivity$OpenCodeWebChromeClient;") for c in c7),
          f"web_inner={sorted(web_inner)}")
    act_inner = [c for c in c7 if c.startswith("Lcom/termux/app/TermuxActivity$")]
    check("classes7: TermuxActivity inner classes >=21 (+5 web, was 16; toggle removed v2.4.1)",
          len(act_inner) >= 21, f"inner={len(act_inner)} classes7={len(c7)}")

REMOVED_WHITELIST = ("META-INF/*.SF", "META-INF/*.RSA", "META-INF/*.MF",
                     "res/**/ic_launcher*", "res/**/ic_foreground*",
                     "res/**/ic_monochrome*", "res/**/ic_launcher_background*")
def gate_baseline(apk, base, allow_removed, allow_classes8=False):
    print(f"== E. Baseline diff vs {pathlib.Path(base['path']).name} ==")
    check("signing cert identical to baseline (install-over)",
          apk["cert"] is not None and apk["cert"] == base["cert"],
          f"candidate={str(apk['cert'])[:16]} baseline={str(base['cert'])[:16]}")
    check("package identical to baseline",
          apk["manifest"].get("package") == base["manifest"].get("package"))
    vc, bvc = apk["manifest"].get("versionCode"), base["manifest"].get("versionCode")
    if vc == bvc:
        warn("versionCode equal to baseline (same build?)", f"{vc}")
    else:
        check("versionCode increased vs baseline", (vc or 0) > (bvc or 0), f"{bvc} -> {vc}")
    check("permissions not silently added",
          set(apk["permissions"]) <= set(base["permissions"]),
          str(sorted(set(apk["permissions"]) - set(base["permissions"]))))
    # Resource id stability: the exact invariant aapt2 relink broke.
    cand, bas = apk["arsc"]["by_name"], base["arsc"]["by_name"]
    moved = [(k, hex(bas[k]), hex(cand[k])) for k in bas if k in cand and cand[k] != bas[k]]
    gone = [k for k in bas if k not in cand]
    check("every baseline resource keeps its exact id", not moved,
          f"{len(moved)} moved" + (f", e.g. {moved[:3]}" if moved else ""))
    check("no baseline resource deleted", not gone, f"{len(gone)} gone, e.g. {gone[:3]}")
    new_res = [k for k in cand if k not in bas]
    if new_res:
        warn("new resources added (ids must not disturb old ones)", str(new_res[:5]))
    def entry_map(a):
        return {i.filename: (i.file_size, i.CRC) for i in a["zip"].infolist()}
    cm, bm = entry_map(apk), entry_map(base)
    removed = sorted(set(bm) - set(cm))
    bad_removed = [n for n in removed
                   if not any(fnmatch.fnmatch(n, p) for p in REMOVED_WHITELIST + tuple(allow_removed))]
    check("removed entries only from whitelist", not bad_removed,
          f"removed={removed} bad={bad_removed}")
    changed = [n for n in cm if n in bm and cm[n] != bm[n]]
    changed_so = [n for n in changed if n.startswith("lib/") and n.endswith(".so")]
    check("native libs unchanged vs baseline", not changed_so, str(changed_so))
    changed_res_xml = [n for n in changed if n.startswith("res/") and n.endswith(".xml")]
    check("no mass res/*.xml change (relink signature)", len(changed_res_xml) <= 20,
          f"{len(changed_res_xml)} res xml changed of {len(changed)} total changed")
    changed_dex = [n for n in changed if n.endswith(".dex")]
    allowed_dex = {"classes7.dex"} | ({"classes8.dex"} if allow_classes8
                                      else set())
    unexpected_dex = sorted(set(changed_dex) - allowed_dex)
    check("dex changes within whitelist (classes7"
          + ("+classes8" if allow_classes8 else "") + " only)",
          not unexpected_dex,
          f"changed={changed_dex} unexpected={unexpected_dex}")
    if allow_classes8:
        if "classes8.dex" not in apk["dex_bytes"]:
            fail("classes8 checks", "no classes8.dex in candidate")
        else:
            other_classes = set()
            for dn, classes in apk["dex_classes"].items():
                if dn != "classes8.dex":
                    other_classes |= classes
            base_r_fields = {(desc, fname)
                             for _dn, desc, fname, _v in base["r_fields"]}
            violations = verify_apk.classes8_violations(
                apk["dex_bytes"]["classes8.dex"], other_classes,
                base_r_fields)
            check("classes8: no duplicate classes vs other dex",
                  not any("duplicat" in v for v in violations),
                  "; ".join(violations)[:300])
            check("classes8: R-field refs subset of baseline R set",
                  not any("R-field refs" in v for v in violations),
                  "; ".join(violations)[:300])
            check("classes8: no inlined 0x7f constants",
                  not any("inlines" in v for v in violations),
                  "; ".join(violations)[:300])

def gate_scripts(apk, strict_assets):
    print("== F. Scripts inside APK ==")
    z = apk["zip"]
    run_sh = z.read("assets/opencode/run.sh").decode("utf-8", "replace")
    inside_sh = z.read("assets/opencode/inside.sh").decode("utf-8", "replace")
    for label, text in (("run.sh", run_sh), ("inside.sh", inside_sh)):
        r = subprocess.run(["bash", "-n"], input=text, capture_output=True, text=True)
        check(f"bash -n assets/{label}", r.returncode == 0, r.stderr.strip()[:200])
        check(f"assets/{label}: set -u, no CRLF, shebang",
              "\nset -u" in text and "\r" not in text and text.startswith("#!"))
        if re.search(r"(curl|wget)[^\n]*\|\s*(ba)?sh\b", text):
            warn(f"assets/{label}: curl|bash present (legacy; download-then-exec preferred)")
        else:
            ok(f"assets/{label}: no curl|bash / wget|sh")
    m = re.search(r'APP_VERSION="([^"]+)"', run_sh)
    check("APP_VERSION == manifest versionName",
          bool(m) and m.group(1) == apk["manifest"].get("versionName"),
          f"APP_VERSION={m.group(1) if m else '?'} manifest={apk['manifest'].get('versionName')}")
    # v2.3.0: public-IP/Tor system removed fully. Legacy cleanup may
    # mention old state filenames, but nothing may generate a proxy,
    # talk Tor control, or query an IP provider.
    both = run_sh + inside_sh
    check("no NEWNYM / Tor control in assets",
          "NEWNYM" not in both and "9050" not in both
          and "socks5" not in both.lower())
    check("no IP providers in assets", not re.search(
          r"ipapi|ipwho|ipify|checkip|ifconfig\.me|icanhazip", both, re.I))
    check("no proxy.env generation in assets", not re.search(
          r"export (http_proxy|https_proxy|all_proxy)=", both)
          and "setup_new_ip" not in both and "valid_ipv4" not in both)
    check("proxy env unset (direct connection)",
          "unset http_proxy" in run_sh and "unset http_proxy" in inside_sh
          and "direct connection" in run_sh)
    check("stage renamed + old label maps",
          '"Termux packages"' in run_sh
          and '"Termux packages + Tor"' in run_sh)
    check("removed IP commands card in assets",
          'MODE="removed"' in run_sh and "was removed in v2.3.0" in run_sh)
    # v2.5.0 auto-pair: managed service + pair, not the TUI/connect page.
    check("web stage renamed + old CLI label maps to idx 4",
          '"Official OpenCode Web (latest)"' in run_sh
          and '"Official OpenCode Web (latest)"|"Official OpenCode CLI (latest)") echo 4' in run_sh)
    check("managed service configured in assets (port/hostname/password)",
          '"$BIN" service set port "$WEB_PORT"' in inside_sh
          and '"$BIN" service set hostname "$WEB_HOST"' in inside_sh
          and '"$BIN" service set password "$WEB_PASSWORD"' in inside_sh
          and '"$BIN" service start' in inside_sh
          and "web_service_configure" in inside_sh)
    check("auto-pair #pair=CODE url 0600, never logged, in assets",
          '"$BIN" pair' in inside_sh
          and "/auth/connect/" in inside_sh
          and "printf '%s/#pair=%s\\n' \"$WEB_URL\" \"$code\"" in inside_sh
          and 'atomic_write "$STATE/web-pair-url"' in inside_sh
          and 'chmod 600 "$STATE/web-pair-url"' in inside_sh
          and not re.search(r"(ui_row|ui_kv|log |echo )[^\n]*\$code", inside_sh)
          and not re.search(r"(ui_row|ui_kv|log )[^\n]*web-pair-url", inside_sh))
    check("pair before web-ready (auth=pair) in assets",
          inside_sh.index("web_pair_publish || return 1")
          < inside_sh.index('echo "auth=pair"')
          and "web_publish_ready" in inside_sh)
    check("primary foreground serve + service fallback in assets",
          "web_service_fallback" in inside_sh
          and '"$BIN" serve --hostname "$WEB_HOST" --port "$WEB_PORT"' in inside_sh
          and "web_canary" in inside_sh and "/api/pair" in inside_sh
          and "web-repair-request" in inside_sh)
    check("web-pair-url excluded from vault/backup/export in assets",
          "--exclude='home/.opencode-apk/web-pair-url'" in run_sh
          and "--exclude='*/web-pair-url'" in run_sh
          and "'*/web-pair-url'" in inside_sh)
    check("web bind localhost only 127.0.0.1:4096 in assets",
          'WEB_HOST="127.0.0.1"' in inside_sh
          and 'WEB_PORT="${OPENCODE_WEB_PORT:-4096}"' in inside_sh
          and 'WEB_URL="http://127.0.0.1:$WEB_PORT"' in inside_sh
          and "0.0.0.0" not in both)
    check("web-url/web-ready written in assets",
          'atomic_echo "$WEB_URL" "$STATE/web-url"' in inside_sh
          and '"$STATE/web-ready"' in inside_sh
          and "web_publish_ready" in inside_sh
          and "gen=$WEB_GEN" in inside_sh)
    check("web-password 0600 + env-passed, never argv, in assets",
          '"$STATE/web-password"' in inside_sh
          and 'chmod 600 "$f"' in inside_sh
          and "OPENCODE_SERVER_PASSWORD=" in inside_sh
          and not re.search(r'"\$BIN" serve[^\n]*password', inside_sh, re.I))
    check("web-password excluded from vault/backup/export in assets",
          "--exclude='home/.opencode-apk/web-password'" in run_sh
          and "--exclude='*/web-password'" in run_sh
          and "'*/web-password'" in inside_sh)
    check("default web launch + cli TUI preserved in assets",
          "web_serve_watchdog" in inside_sh
          and "cli|opencode-cli) MODE=\"run\"; CLI_MODE=1" in inside_sh
          and 'if [ "$CLI_MODE" = "1" ]; then exec "$BIN" "$@"' in inside_sh
          and "OpenCode Web (default, in WebView)" in run_sh
          and "oc cli [args]" in run_sh)
    if "remain-on-exit" in inside_sh:
        check("dead tmux pane handled (pane_dead/respawn/kill-session)",
              bool(re.search(r"pane_dead|respawn-pane|kill-session", inside_sh)),
              "remain-on-exit without dead-pane recovery = reopen shows corpse")

    # ---- v2.6.0 gates ----
    names = set(z.namelist())
    check("v2.6.0 fonts bundled (Geist/Newsreader + OFL)",
          {"assets/fonts/Geist-Regular.ttf", "assets/fonts/Geist-Medium.ttf",
           "assets/fonts/Newsreader-Medium.ttf", "assets/fonts/OFL.txt"} <= names
          and all(z.read(n)[:4] in (b"\x00\x01\x00\x00", b"OTTO")
                  for n in names if n.endswith(".ttf")))
    dex7 = z.read("classes7.dex")
    check("v2.6.0 DOM probe rejects no-server page (dex strings)",
          b"No OpenCode server found" in dex7
          and b"Connect to a server" in dex7
          and b"opencode-rune.signin" in dex7
          and b"web-repair-request" in dex7)
    check("v2.6.0 loading design in dex (wordmark/footer/steps)",
          b"YOUR CODING AGENT, ON YOUR PHONE" in dex7
          and b"127.0.0.1:4096" in dex7 and b"01  Start" in dex7
          and b"fonts/Newsreader-Medium.ttf" in dex7
          and b"fonts/Geist-Medium.ttf" in dex7)
    check("v2.6.0 opencode-web wrapper in dex",
          b"opencode-web" in dex7)
    check("v2.6.0 no violet/cyan palette in assets",
          "167;139;250" not in both and "103;232;249" not in both
          and "#a78bfa" not in both.lower())
    check("v2.6.0 service.json + web runtime excluded from vault",
          "service.json" in run_sh and "service.json" in inside_sh
          and "web-repair-request" in run_sh and "web.log" in run_sh)
    check("v2.6.0 opencode-web command + truthful status in assets",
          "web_cmd()" in run_sh and "opencode-web" in run_sh
          and "web-status" in inside_sh and "web-restart" in inside_sh)
    check("v2.6.0 installer alt-screen re-enter + human stage labels",
          "ui_enter" in run_sh and '"Base packages"' in run_sh
          and '"Backup"' in run_sh)
    if strict_assets:
        for label, text, src in (("run.sh", run_sh, SRC_RUN), ("inside.sh", inside_sh, SRC_INSIDE)):
            check(f"assets/{label} == source tree", src.exists() and src.read_text() == text)
    else:
        for label, text, src in (("run.sh", run_sh, SRC_RUN), ("inside.sh", inside_sh, SRC_INSIDE)):
            if src.exists() and src.read_text() != text:
                warn(f"assets/{label} differs from source tree (old APK or stale build)")

# ---------------------------------------------------------------- simulation
def _stub(d, name, body):
    p = pathlib.Path(d) / name
    p.write_text("#!/bin/bash\n" + body); p.chmod(0o755); return p

def _sandbox(base, name, *, installed=True, debian=True, apt_rc=1, proot_rc=0,
             config=None, with_tools=True):
    root = pathlib.Path(base) / name
    home, prefix, vault, stubd = root/"home", root/"prefix", root/"vault", root/"stub"
    for d in (home, prefix/"bin", vault, stubd): d.mkdir(parents=True)
    state = home / ".opencode-apk"; state.mkdir()
    if installed: (state/"installed").touch()
    if config: (state/"config.env").write_text(config)
    if debian:
        r = prefix/"var/lib/proot-distro/containers/debian/rootfs"
        (r/"bin").mkdir(parents=True); (r/"etc").mkdir(parents=True)
        _stub(r/"bin", "bash", "exit 0\n")
        (r/"etc/debian_version").write_text("12\n")
        (r/"etc/resolv.conf").write_text("nameserver 8.8.8.8\n")
    log = root/"calls.log"
    _stub(stubd, "sleep", f'echo "sleep $*" >> {log}\nexec /bin/sleep 0.02\n')
    _stub(stubd, "termux-wake-lock", "exit 0\n")
    _stub(stubd, "termux-setup-storage", "exit 0\n")
    _stub(stubd, "getprop", "echo 36\n")
    _stub(stubd, "apt-get", f'echo "apt-get $*" >> {log}\nexit {apt_rc}\n')
    _stub(stubd, "dpkg", "exit 0\n")
    _stub(stubd, "curl", f'echo "curl $*" >> {log}\nexit 1\n')
    _stub(stubd, "tor", f'echo "tor $*" >> {log}\nexit 1\n')
    _stub(stubd, "proot-distro",
          f'echo "proot-distro $*" >> {log}\n'
          'if [ "$1 $2" = "login --help" ]; then echo "--shared-home --kernel"; exit 0; fi\n'
          f"exit {proot_rc}\n")
    if with_tools:
        for t in ("git", "tmux", "xz"): _stub(stubd, t, "exit 0\n")
    env = {"HOME": str(home), "PREFIX": str(prefix), "OPENCODE_VAULT": str(vault),
           "OPENCODE_FILES_ROOT": str(root/"files"),
           "PATH": f"{stubd}:/usr/bin:/bin", "TERM": "xterm"}
    return root, home, state, env, log

def _run(script, args, env, timeout=20):
    try:
        r = subprocess.run(["bash", str(script)] + args, capture_output=True,
                           text=True, timeout=timeout, env=env)
        return r.returncode, r.stdout + r.stderr
    except subprocess.TimeoutExpired:
        return "TIMEOUT", ""

def gate_simulation():
    """Adversarial launch simulation against SOURCE scripts. Encodes the
    v2.2.2 must-fix list; expected to FAIL on v2.2.1 source."""
    print("== G. Adversarial simulation (source scripts, stubbed commands) ==")
    import time
    with tempfile.TemporaryDirectory(prefix="oc-gates-") as td:
        # 1. Read-only-ish commands must work offline with tools missing:
        #    status/backup/vault must not die in ensure_termux_packages.
        for mode in ("status", "backup", "vault"):
            root, _h, _s, env, _l = _sandbox(td, f"off-{mode}")
            for t in ("proot-distro", "curl"): (root/"stub"/t).unlink()
            rc, _out = _run(SRC_RUN, [mode], env)
            check(f"sim: '{mode}' works offline, tools missing", rc == 0, f"rc={rc}")
        # 2. help must be pure: no proot login probe when marker missing.
        root, _h, _s, env, log = _sandbox(td, "help-pure", installed=False)
        rc, _out = _run(SRC_RUN, ["help"], env)
        check("sim: 'help' card, web default + oc cli, no IP commands",
              "◆ OpenCode · Commands" in _out
              and "OpenCode Web (default, in WebView)" in _out
              and "oc cli" in _out and "new-ip" not in _out,
              f"rc={rc} out={_out[:200]}")
        calls = log.read_text() if log.exists() else ""
        check("sim: 'help' never logs into Debian", rc == 0 and "login debian" not in calls,
              f"rc={rc} calls={calls.strip()[:120]}")
        # 3. v2.3.0 removed IP system: legacy Tor/IP state is cleaned
        #    up, removed commands show a card, tor is never invoked.
        root, _h, state, env, log = _sandbox(td, "removed-ip",
                                             config="TOR_ENABLED=1\n")
        for name in ("tor.pid", "ip-daemon.pid", "proxy.env", "torrc",
                     "ip-history.log", "last-newnym"):
            (state/name).write_text("legacy\n")
        rc, out = _run(SRC_RUN, ["new-ip"], env)
        calls = log.read_text() if log.exists() else ""
        check("sim: removed 'new-ip' card + direct connection",
              rc == 0 and "was removed in v2.3.0" in out
              and "direct connection" in out, f"rc={rc} out={out[:200]}")
        check("sim: legacy Tor/IP state cleaned, tor never called",
              not any((state/n).exists() for n in
                      ("tor.pid", "ip-daemon.pid", "proxy.env", "torrc"))
              and "tor " not in calls,
              f"left={[n for n in ('tor.pid','proxy.env') if (state/n).exists()]} calls={calls[:120]}")
        # 4. OpenCode exiting 1 must not be relaunched by login retry.
        root, _h, _s, env, log = _sandbox(td, "login-rc1", proot_rc=1, config="UPDATE_CHECK=0\n")
        rc, _out = _run(SRC_RUN, ["auto"], env)
        logins = (log.read_text().count("login debian") if log.exists() else 0)
        check("sim: login exit 1 not retried (single launch)", logins == 1,
              f"logins={logins} rc={rc}")
        # 5. Launch lock held by an unrelated 'run.sh' cmdline must not
        #    permanently block opening (owner identity must be stronger).
        root, _h, state, env, _l = _sandbox(td, "lock-other", config="UPDATE_CHECK=0\n")
        proc = subprocess.Popen(["bash", "-c", "exec -a 'bash /some/other/run.sh' /bin/sleep 15"])
        try:
            lock = state/".lock-launch"; lock.mkdir()
            (lock/"pid").write_text(str(proc.pid) + "\n")
            rc, out = _run(SRC_RUN, ["auto"], env)
            check("sim: foreign run.sh lock does not block launch",
                  "already running" not in out, f"rc={rc}")
        finally:
            proc.kill()
        # 6. inside.sh: dead tmux pane must be respawned/replaced, not attached.
        root = pathlib.Path(td)/"inside-dead"; home = root/"home"; bind = home/".opencode/bin"
        for d in (home/".opencode-apk", home/"opencodefiles", bind): d.mkdir(parents=True)
        state = home/".opencode-apk"
        (state/"tools-installed").touch(); (state/"tools-v3-installed").touch()
        (state/"latest-version-cache").write_text(f"{int(time.time())}\n1.2.3\n")
        log = root/"calls.log"
        oc = bind/"opencode"
        oc.write_text("#!/bin/bash\n#" + "x"*1100000 +
                      f'\necho "opencode-ran $*" >> {log}\n'
                      'if [ "$1" = "--version" ]; then echo 1.2.3; fi\nexit 0\n')
        oc.chmod(0o755)
        _stub(bind, "sleep", "exec /bin/sleep 0.02\n")
        _stub(bind, "apt-get", "exit 1\n"); _stub(bind, "dpkg", "exit 0\n")
        _stub(bind, "curl", "exit 1\n")
        for t in ("git", "zip", "rsync", "tree", "sqlite3", "htop"): _stub(bind, t, "exit 0\n")
        _stub(bind, "tmux",
              f'echo "tmux $*" >> {log}\n'
              'case "$1" in\n'
              ' ls) exit 0;; has-session) exit 0;;\n'
              ' list-panes|display-message) echo 1;;\n'   # pane_dead=1
              ' attach-session) echo "OpenCode exited. Press Enter to close."; exit 0;;\n'
              ' *) exit 0;; esac\n')
        env = {"OPENCODE_INSIDE_HOME": str(home), "HOME": str(home),
               "PATH": "/usr/bin:/bin", "TERM": "xterm-256color"}
        rc, _out = _run(SRC_INSIDE, ["run"], env)
        calls = log.read_text() if log.exists() else ""
        check("sim: dead tmux pane respawned/replaced on reopen",
              bool(re.search(r"respawn-pane|kill-session|new-session", calls)),
              f"rc={rc} tmux calls={[l for l in calls.splitlines() if l.startswith('tmux')][-3:]}")
        # 7. inside.sh 'version' must be a probe: no apt when tools missing.
        root = pathlib.Path(td)/"inside-version"; home = root/"home"; bind = home/".opencode/bin"
        for d in (home/".opencode-apk", home/"opencodefiles", bind): d.mkdir(parents=True)
        state = home/".opencode-apk"
        (state/"latest-version-cache").write_text(f"{int(time.time())}\n1.2.3\n")
        log = root/"calls.log"
        oc = bind/"opencode"
        oc.write_text("#!/bin/bash\n#" + "x"*1100000 +
                      '\nif [ "$1" = "--version" ]; then echo 1.2.3; fi\nexit 0\n')
        oc.chmod(0o755)
        _stub(bind, "sleep", "exec /bin/sleep 0.02\n")
        _stub(bind, "apt-get", f'echo "apt-get $*" >> {log}\nexit 1\n')
        _stub(bind, "dpkg", "exit 0\n"); _stub(bind, "curl", "exit 1\n")
        env = {"OPENCODE_INSIDE_HOME": str(home), "HOME": str(home),
               "PATH": "/usr/bin:/bin", "TERM": "xterm-256color"}
        rc, _out = _run(SRC_INSIDE, ["version"], env)
        calls = log.read_text() if log.exists() else ""
        check("sim: inside 'version' is read-only (no apt, rc 0)",
              rc == 0 and "apt-get" not in calls, f"rc={rc} calls={calls.strip()[:100]}")

def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("apk")
    ap.add_argument("--baseline", default=None)
    ap.add_argument("--expect-version", default=None)
    ap.add_argument("--strict-assets", action="store_true")
    ap.add_argument("--sim", action="store_true", help="adversarial source simulation")
    ap.add_argument("--allow-removed", action="append", default=[])
    ap.add_argument("--allow-classes8", action="store_true",
                    help="classes8.dex may differ from baseline (touch work); "
                         "enables duplicate/R-subset/inlined-const checks")
    args = ap.parse_args()

    apk = load_apk(args.apk)
    print(f"Candidate: {args.apk}")
    print(f"  package={apk['manifest'].get('package')} "
          f"version={apk['manifest'].get('versionName')} ({apk['manifest'].get('versionCode')}) "
          f"dex={len(apk['dex_names'])} classes={len(apk['classes'])} "
          f"arsc_entries={len(apk['arsc']['entries'])} cert={str(apk['cert'])[:16]}")
    gate_structure(apk)
    gate_manifest(apk, args.expect_version)
    gate_arsc(apk)
    gate_dex_r(apk)
    baseline_path = args.baseline
    if baseline_path is None and DEFAULT_BASELINE.exists() and \
            pathlib.Path(args.apk).resolve() != DEFAULT_BASELINE.resolve():
        baseline_path = str(DEFAULT_BASELINE)
    if baseline_path:
        gate_baseline(apk, load_apk(baseline_path), args.allow_removed,
                      allow_classes8=args.allow_classes8)
    elif args.allow_classes8:
        fail("classes8 checks require a baseline APK")
    else:
        warn("no baseline APK; diff gates skipped")
    gate_scripts(apk, args.strict_assets)
    if args.sim:
        gate_simulation()
    print(f"\n{passed} passed, {failed} failed, {warned} warnings")
    return 1 if failed else 0

if __name__ == "__main__":
    sys.exit(main())
