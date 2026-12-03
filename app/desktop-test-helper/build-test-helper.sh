#!/bin/bash
# Separate developer-only bundle. Never copied into Pack.app or DMG.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd -P)"
PRODUCT=PackDesktopTestHelper
PLIST=Info.plist
if [ "${1:-}" = "--window" ]; then
  PRODUCT=PackDesktopTestWindow
  PLIST=WindowInfo.plist
  shift
fi
if [ "$#" -ne 1 ] || [[ "$1" != /*.app ]]; then
  echo "Usage: bash $0 [--window] /absolute/new-output.app" >&2
  exit 2
fi
APP="$1"
if [ -e "$APP" ] || [ -L "$APP" ]; then
  echo "Output already exists; refusing overwrite." >&2
  exit 1
fi
[ -d "$(dirname "$APP")" ]
swift build --package-path "$ROOT" --product "$PRODUCT"
BIN="$(swift build --package-path "$ROOT" --show-bin-path)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pack-desktop-test.XXXXXX")"
STAGE="$TMP/$PRODUCT.app"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$STAGE/Contents/MacOS"
cp "$BIN/$PRODUCT" "$STAGE/Contents/MacOS/"
cp "$ROOT/$PLIST" "$STAGE/Contents/Info.plist"
# Like the existing debug App build, default to ad-hoc signing. Unlike the
# old App script, signing/verification failure is fatal. An explicit signing
# identity may be supplied on a dedicated developer Mac.
codesign --force --sign "${PACK_DESKTOP_TEST_SIGN_IDENTITY:--}" "$STAGE"
codesign --verify --strict "$STAGE"
mkdir "$APP"
mv "$STAGE/Contents" "$APP/Contents"
codesign --verify --strict "$APP"
echo "Built independent desktop test bundle: $APP"
