#!/bin/bash
# Regression tests for make-bundle.sh path safety and no-clobber publication.
# All negative cases must fail before invoking a real Swift toolchain.
set -euo pipefail
unset PACK_TRIAL_REVISION  # Only the dedicated DMG test below injects a trial revision.
ROOT="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pack-bundle-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

TARGET="$TMP/existing.app"
mkdir -p "$TARGET"
printf 'preserve-me\n' > "$TARGET/sentinel.txt"

if bash "$ROOT/make-bundle.sh" "$TARGET" >"$TMP/existing.log" 2>&1; then
  echo "FAIL: existing explicit output path was accepted" >&2
  exit 1
fi
grep -Fq "Output already exists" "$TMP/existing.log" || {
  echo "FAIL: existing output was not rejected before the build" >&2
  cat "$TMP/existing.log" >&2
  exit 1
}
[ "$(cat "$TARGET/sentinel.txt")" = "preserve-me" ] || {
  echo "FAIL: existing output content was modified" >&2
  exit 1
}

RELATIVE="$TMP/relative.app"
mkdir -p "$RELATIVE"
printf 'relative-preserve\n' > "$RELATIVE/sentinel.txt"
(
  cd "$TMP"
  if bash "$ROOT/make-bundle.sh" "relative.app" >"$TMP/relative.log" 2>&1; then
    echo "FAIL: existing relative output path was accepted" >&2
    exit 1
  fi
)
grep -Fq "Output already exists" "$TMP/relative.log" || {
  echo "FAIL: relative output was not resolved against the caller directory" >&2
  cat "$TMP/relative.log" >&2
  exit 1
}
[ "$(cat "$RELATIVE/sentinel.txt")" = "relative-preserve" ] || {
  echo "FAIL: relative output content was modified" >&2
  exit 1
}

if bash "$ROOT/make-bundle.sh" "$TMP/not-an-app" >"$TMP/extension.log" 2>&1; then
  echo "FAIL: output without .app suffix was accepted" >&2
  exit 1
fi

LINK="$TMP/existing-link.app"
ln -s "$TARGET" "$LINK"
if bash "$ROOT/make-bundle.sh" "$LINK" >"$TMP/symlink.log" 2>&1; then
  echo "FAIL: existing symlink output path was accepted" >&2
  exit 1
fi
[ "$(cat "$TARGET/sentinel.txt")" = "preserve-me" ] || {
  echo "FAIL: symlink target content was modified" >&2
  exit 1
}

# Reproduce a destination directory appearing during Swift build. The build
# and codesign commands are stubbed; the test verifies publication refuses the
# path and leaves the concurrently-created directory untouched.
FIXTURE="$TMP/fixture-app"
STUBS="$TMP/stubs"
RACE_TARGET="$TMP/race.app"
mkdir -p "$FIXTURE/.build/debug" "$FIXTURE/ui-mock/avatars" "$STUBS"
cp "$ROOT/make-bundle.sh" "$FIXTURE/make-bundle.sh"
cp "$ROOT/Info.plist" "$FIXTURE/Info.plist"
cp "$ROOT/ui-mock/avatars/dispatcher.webp" "$ROOT/ui-mock/avatars/absent.webp" "$FIXTURE/ui-mock/avatars/"
cp "$ROOT/ui-mock/mark.png" "$FIXTURE/ui-mock/mark.png"
printf '#!/bin/sh\nexit 0\n' > "$FIXTURE/.build/debug/PackApp"
chmod +x "$FIXTURE/.build/debug/PackApp"
cat > "$STUBS/swift" <<'SH'
#!/bin/bash
if [ -n "${PACK_TEST_RACE_TARGET:-}" ]; then
  mkdir -p "$PACK_TEST_RACE_TARGET"
  printf 'created-during-build\n' > "$PACK_TEST_RACE_TARGET/sentinel.txt"
fi
SH
cat > "$STUBS/codesign" <<'SH'
#!/bin/sh
if [ "$1" = "${PACK_TEST_FAIL_CODESIGN:-}" ]; then
  echo 'fixture codesign failed' >&2
  exit 1
fi
exit 0
SH
chmod +x "$STUBS/swift" "$STUBS/codesign"
if PATH="$STUBS:$PATH" PACK_TEST_RACE_TARGET="$RACE_TARGET" \
  bash "$FIXTURE/make-bundle.sh" "$RACE_TARGET" >"$TMP/race.log" 2>&1; then
  echo "FAIL: concurrently-created output path was accepted" >&2
  exit 1
fi
grep -Fq "Output path appeared during build" "$TMP/race.log" || {
  echo "FAIL: publication did not report the output-path race" >&2
  cat "$TMP/race.log" >&2
  exit 1
}
[ "$(cat "$RACE_TARGET/sentinel.txt")" = "created-during-build" ] || {
  echo "FAIL: concurrently-created destination was modified" >&2
  exit 1
}
[ ! -e "$RACE_TARGET/Pack.app" ] || {
  echo "FAIL: bundle was moved inside the concurrently-created destination" >&2
  exit 1
}

# Fail both signing and validation before clobbering the normal developer
# bundle, and before reserving any explicit output path.
OLD_BUNDLE="$FIXTURE/Pack.app"
mkdir "$OLD_BUNDLE"
printf 'preserve-existing-build\n' > "$OLD_BUNDLE/sentinel.txt"
for flag in --force --verify; do
  if PATH="$STUBS:$PATH" PACK_TEST_FAIL_CODESIGN="$flag" \
    bash "$FIXTURE/make-bundle.sh" > "$TMP/codesign.log" 2>&1; then
    echo "FAIL: codesign $flag failure was ignored" >&2
    exit 1
  fi
  grep -Fq 'fixture codesign failed' "$TMP/codesign.log"
  [ "$(cat "$OLD_BUNDLE/sentinel.txt")" = preserve-existing-build ]
  NEW_TARGET="$TMP/signing-failed.app"
  if PATH="$STUBS:$PATH" PACK_TEST_FAIL_CODESIGN="$flag" \
    bash "$FIXTURE/make-bundle.sh" "$NEW_TARGET" > "$TMP/codesign.log" 2>&1; then
    echo "FAIL: invalid new bundle was published" >&2
    exit 1
  fi
  [ ! -e "$NEW_TARGET" ]
done

echo "PASS make-bundle output and signature safety"

# Use the real DMG staging entry with a throwaway builder: no Swift,
# signing, Engine, hdiutil, network or user workspace is involved.
SCOPE="$TMP/release scope"
mkdir -p "$SCOPE/app" "$SCOPE/installer"
cp "$ROOT/../installer/stage-release-app.sh" "$SCOPE/installer/"
cat > "$SCOPE/app/make-bundle.sh" <<'SH'
set -euo pipefail
[ -z "${PACK_TRIAL_REVISION+x}" ] || { echo "Trial variable leaked" >&2; exit 3; }
res="$1/Contents/Resources"
mkdir -p "$res"
id=com.cyou.pack
revision=''
case "$SAMPLE" in
  regular) ;;
  trial-id) id=com.cyou.pack.trial ;;
  revision) revision='<key>PackTrialRevision</key><string></string>' ;;
  helper) : > "$res/freefall-preview.py" ;;
  dangling) ln -s absent "$res/freefall-preview.py" ;;
  *) exit 4 ;;
esac
cat > "$1/Contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>$revision
</dict></plist>
PLIST
SH
stage_sample() {
  PACK_TRIAL_REVISION=0123456789abcdef0123456789abcdef01234567 SAMPLE="$1" \
    bash "$SCOPE/installer/stage-release-app.sh" "$SCOPE/$1.app" "${PACK_PYTHON:-python3}"
}
stage_sample regular
for sample in trial-id revision helper dangling; do
  if stage_sample "$sample" >"$TMP/release.log" 2>&1; then
    echo "FAIL: non-release App accepted: $sample" >&2
    exit 1
  fi
  grep -Fq "Refusing non-release App in DMG" "$TMP/release.log"
done
echo "PASS DMG App isolation: trial environment filtered; trial ID, revision, helper and link refused"
