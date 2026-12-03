#!/bin/bash
# Prepare a synthetic Computer Use smoke test without opening apps or requesting TCC permissions.
set -euo pipefail

if [[ $# -ne 0 ]]; then
  echo 'Usage: bash app/prepare-desktop-smoke.sh' >&2
  exit 2
fi
if [[ $(uname -s) != Darwin ]]; then
  echo 'Requires macOS 14 or later.' >&2
  exit 2
fi
if ! VERSION="$(sw_vers -productVersion 2>/dev/null)" ||
    [[ ! "$VERSION" =~ ^[0-9]{1,3}(\.[0-9]+){0,2}$ ]] || (( 10#${VERSION%%.*} < 14 )); then
  echo 'Requires macOS 14 or later; could not confirm a supported macOS version.' >&2
  exit 2
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
NODE="$(command -v node || true)"
if [[ "$NODE" != /* || ! -x "$NODE" ]] ||
    ! NODE_MAJOR="$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null)" ||
    [[ "$NODE_MAJOR" != 22 ]]; then
  echo 'Requires Node.js 22 on PATH.' >&2
  exit 2
fi
if ! xcrun --find swift >/dev/null 2>&1; then
  echo 'Requires Xcode Command Line Tools with Swift available.' >&2
  exit 2
fi
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/pack-desktop-smoke.XXXXXX")"
KEEP=0
trap 'if [[ "$KEEP" == 0 ]]; then rm -rf -- "$STAGE"; fi' EXIT
CANONICAL_STAGE="$(cd "$STAGE" && pwd -P)"
STAGE="$CANONICAL_STAGE"

bash "$ROOT/app/make-bundle.sh" "$STAGE/Pack.app"
PACK_DESKTOP_TEST_SIGN_IDENTITY=- bash "$ROOT/app/desktop-test-helper/build-test-helper.sh" "$STAGE/Helper.app"
PACK_DESKTOP_TEST_SIGN_IDENTITY=- bash "$ROOT/app/desktop-test-helper/build-test-helper.sh" --window "$STAGE/Fixture.app"
for BUNDLE in Pack Helper Fixture; do
  codesign --verify --strict "$STAGE/$BUNDLE.app"
done

HELPER="$STAGE/Helper.app/Contents/MacOS/PackDesktopTestHelper"
for MODE in default action; do
  STATUS=0
  if [[ "$MODE" == default ]]; then
    "$HELPER" >"$STAGE/rejected.out" 2>"$STAGE/rejected.err" || STATUS=$?
  else
    "$HELPER" --readAX >"$STAGE/rejected.out" 2>"$STAGE/rejected.err" || STATUS=$?
  fi
  if [[ "$STATUS" != 2 || -s "$STAGE/rejected.out" || $(cat "$STAGE/rejected.err") != desktop_test_helper_disabled ]]; then
    echo 'The isolated helper did not reject the command as expected.' >&2
    exit 1
  fi
done
rm -- "$STAGE/rejected.out" "$STAGE/rejected.err"
"$HELPER" --preflight | "$NODE" -e '
  const result = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
  if (!result || Object.keys(result).sort().join(",") !== "accessibility,screenRecording" ||
      typeof result.accessibility !== "boolean" || typeof result.screenRecording !== "boolean") {
    throw new Error("Unexpected desktop helper preflight schema");
  }
  console.log("Permission snapshot (no grants requested):", JSON.stringify(result));
'

KEEP=1
printf '\nPrepared and verified bundles in %s\n' "$STAGE"
printf 'To start the synthetic GUI smoke test from a dedicated test account:\n'
printf 'PACK_DESKTOP_FIXTURE=1 PACK_DESKTOP_FIXTURE_NODE=%q PACK_DESKTOP_FIXTURE_REPO=%q %q\n' \
  "$NODE" "$ROOT" "$STAGE/Pack.app/Contents/MacOS/PackApp"
printf 'In Agent Management: decline first, then grant, simulate a read, stop, wait for idle, and grant again.\n'
printf 'No system permission change, native window read, screenshot or desktop mutation is part of this test.\n'
