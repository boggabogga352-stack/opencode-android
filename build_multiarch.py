#!/usr/bin/env python3
"""Build x86_64 and universal variants from the arm64 v2.7.0 APK.

Only lib/ entries change: the x86_64 bootstrap + libtermux come from
the official Termux x86_64 release APK, liblocal-socket is compiled
from termux-shared source with the NDK (static libc++, same JNI
symbols). Everything else - dex, resources, assets, manifest - is
byte-identical to the arm64 build, signed with the same cert.
"""
import pathlib
import sys
import tempfile
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))
import build_v222 as B  # noqa: E402

SRC = ROOT / "dist/OpenCode-v2.7.0-arm64.apk"
X86_LIBS = ROOT / "dist/multiarch"
LIB_NAMES = ["libtermux-bootstrap.so", "libtermux.so", "liblocal-socket.so"]
SIG_PREFIXES = ("META-INF/",)
SIG_SUFFIXES = (".SF", ".RSA", ".DSA", ".EC")


def is_sig(name):
    return name.startswith(SIG_PREFIXES) and (
        name.endswith(SIG_SUFFIXES) or name == "META-INF/MANIFEST.MF")


def assemble_variant(out_path, mode):
    """mode: 'x86_64' replaces arm64 libs, 'universal' adds x86_64 libs."""
    x86 = {f"lib/x86_64/{n}": (X86_LIBS / n).read_bytes() for n in LIB_NAMES}
    with tempfile.TemporaryDirectory(prefix=".oc-multi-", dir=ROOT / "dist") as td:
        unsigned = pathlib.Path(td) / "unsigned.apk"
        aligned = pathlib.Path(td) / "aligned.apk"
        with zipfile.ZipFile(SRC) as zin, zipfile.ZipFile(
                unsigned, "w", zipfile.ZIP_DEFLATED) as zout:
            for item in zin.infolist():
                if is_sig(item.filename):
                    continue
                if mode == "x86_64" and item.filename.startswith("lib/arm64-v8a/"):
                    continue
                zout.writestr(item, zin.read(item.filename))
            for name, data in sorted(x86.items()):
                zout.writestr(name, data, zipfile.ZIP_DEFLATED)
        rc, _ = B.run([str(B.BT / "zipalign"), "-f", "-p", "4",
                       str(unsigned), str(aligned)])
        assert rc == 0, "zipalign failed"
        rc, _ = B.run([str(B.BT / "zipalign"), "-c", "-p", "4", str(aligned)])
        assert rc == 0, "zipalign check failed"
        store_pw, key_pw = B.read_signing_passwords()
        env = B.tool_env({"OC_KS_PASS": store_pw, "OC_KEY_PASS": key_pw})
        rc, _ = B.run([str(B.BT / "apksigner"), "sign",
                       "--ks", str(B.KEYSTORE), "--ks-key-alias", B.KEY_ALIAS,
                       "--ks-pass", "env:OC_KS_PASS",
                       "--key-pass", "env:OC_KEY_PASS",
                       "--v1-signing-enabled", "true",
                       "--v2-signing-enabled", "true",
                       "--v3-signing-enabled", "true",
                       "--out", str(out_path), str(aligned)],
                      env=env, secrets=(store_pw, key_pw))
        assert rc == 0, "apksigner failed"
    idsig = pathlib.Path(str(out_path) + ".idsig")
    if idsig.exists():
        idsig.unlink()


def verify(out_path, expect_native):
    rc, out = B.run([str(B.BT / "apksigner"), "verify", "--verbose",
                     "--print-certs", str(out_path)], echo=False)
    assert rc == 0, f"apksigner verify failed: {out[-500:]}"
    assert "b6da01480eefd5fbf2cd3771b8d1021ec791304bdd6c4bf41d3faabad48ee5e1" \
        in out.replace(":", "").lower(), \
        "cert mismatch vs base"
    rc, badging = B.run([str(B.BT / "aapt2"), "dump", "badging",
                         str(out_path)], echo=False)
    assert rc == 0
    assert "versionCode='2700'" in badging and "versionName='2.7.0'" in badging
    assert f"native-code: {expect_native}" in badging, \
        [l for l in badging.splitlines() if "native" in l]
    with zipfile.ZipFile(out_path) as z:
        libs = sorted(n for n in z.namelist() if n.startswith("lib/"))
        run = z.read("assets/opencode/run.sh").decode()
        assert 'APP_VERSION="2.7.0"' in run and "lxc_arch" in run
    print(f"OK {out_path.name}: {out_path.stat().st_size} B "
          f"sha256={B.sha256_file(out_path)}")
    print(f"   libs: {libs}")


if __name__ == "__main__":
    assert SRC.exists(), f"build arm64 first: {SRC}"
    for n in LIB_NAMES:
        assert (X86_LIBS / n).exists(), f"missing {X86_LIBS / n}"
    x86_out = ROOT / "dist/OpenCode-v2.7.0-x86_64.apk"
    uni_out = ROOT / "dist/OpenCode-v2.7.0-universal.apk"
    assemble_variant(x86_out, "x86_64")
    verify(x86_out, "'x86_64'")
    assemble_variant(uni_out, "universal")
    verify(uni_out, "'arm64-v8a' 'x86_64'")
    print("MULTIARCH BUILD OK")
