#!/bin/bash
# Compile TermuxActivity + OpenCodeSetup -> dist/classes7-v260.dex
# Surgical build: only these classes go in classes7.dex (as in every
# release since v2.2.2); terminal/* sources are compiled only so
# symbols resolve (they ship in classes8.dex, untouched).
set -eu
cd "$(dirname "$0")"
export JAVA_HOME="$PWD/toolchain/jdk"
export PATH="$JAVA_HOME/bin:$PATH"
OUT="${1:-dist/classes7-v260.dex}"
WORK="$(mktemp -d dist/.c7build.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/classes" "$WORK/dex" /tmp/aar-jars
if [ ! -f /tmp/aar-jars/.done ]; then
  python3 - <<'PY'
import zipfile, pathlib
out = pathlib.Path('/tmp/aar-jars')
for aar in pathlib.Path('local-repo').rglob('*.aar'):
    try:
        z = zipfile.ZipFile(aar)
        if 'classes.jar' in z.namelist():
            name = aar.parent.parent.name + '-' + aar.parent.name + '-' + aar.stem + '.jar'
            (out / name).write_bytes(z.read('classes.jar'))
    except Exception:
        pass
(out / '.done').write_text('ok')
PY
fi
CP="toolchain/android-sdk/platforms/android-36/android.jar"
CP="$CP:termux-app/app/build/intermediates/javac/debug/compileDebugJavaWithJavac/classes"
CP="$CP:termux-app/app/build/intermediates/compile_and_runtime_not_namespaced_r_class_jar/debug/processDebugResources/R.jar"
CP="$CP:termux-app/termux-shared/build/intermediates/compile_library_classes_jar/debug/bundleLibCompileToJarDebug/classes.jar"
CP="$CP:termux-app/terminal-view/build/intermediates/compile_library_classes_jar/debug/bundleLibCompileToJarDebug/classes.jar"
CP="$CP:termux-app/terminal-emulator/build/intermediates/compile_library_classes_jar/debug/bundleLibCompileToJarDebug/classes.jar"
CP="$CP:/tmp/aar-jars/*"
CP="$CP:$(find local-repo -name '*.jar' ! -path '*gradle*' ! -path '*jetifier*' ! -path '*lint*' | tr '\n' ':')"
toolchain/jdk/bin/javac -proc:none -source 17 -target 17 -cp "$CP" -d "$WORK/classes" \
  termux-app/app/src/main/java/com/termux/app/*.java \
  termux-app/app/src/main/java/com/termux/app/api/file/*.java \
  termux-app/app/src/main/java/com/termux/app/fragments/settings/termux_float/*.java \
  termux-app/app/src/main/java/com/termux/app/terminal/*.java \
  2>&1 | grep -v "warning:\|Note:" || true
test -f "$WORK/classes/com/termux/app/TermuxActivity.class"
# Dex ONLY our two classes (+ inner/lambda classes).
toolchain/android-sdk/build-tools/36.0.0/d8 --min-api 21 \
  --lib toolchain/android-sdk/platforms/android-36/android.jar \
  --output "$WORK/dex" \
  $(find "$WORK/classes/com/termux/app" -maxdepth 1 -name '*.class') \
  $(find "$WORK/classes/com/termux/app/api/file" -name '*.class') \
  $(find "$WORK/classes/com/termux/app/fragments/settings/termux_float" -name '*.class')
mkdir -p "$(dirname "$OUT")"
cp "$WORK/dex/classes.dex" "$OUT"
echo "built $OUT $(stat -c%s "$OUT") bytes"
python3 - "$OUT" <<'PY'
import sys
sys.path.insert(0, '.')
import verify_apk
data = open(sys.argv[1], 'rb').read()
_r, classes = verify_apk.dex_r_fields(data)
print(len(classes), 'classes:', sorted(classes)[:4], '...')
PY
