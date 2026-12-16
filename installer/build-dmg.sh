#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYROOT="${PACK_BUILD_PYTHON_ROOT:-$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/python}"
VENV="${PACK_BUILD_VENV:-$HOME/.pack/local-hub/.venv}"
ENGINE="${PACK_BUILD_ENGINE:-$HOME/pack-headless-l2}"
OUT="${1:-$HOME/commander-work/Pack-local-installer.dmg}"
ENGINE_LOCK="${PACK_BUILD_ENGINE_LOCK:-$ROOT/installer/engine.lock.json}"
fail() { echo "Pack DMG preflight failed: $*" >&2; exit 1; }

check_engine() {
  local payload="$1" lock="$2" contract
  "$PYROOT/bin/python3" "$ROOT/installer/engine-lock.py" verify --engine "$payload" --lock "$lock" ||
    fail "Engine payload lock verification failed: $payload"
  for contract in 'PACK_L2_SOCKET_DIR' 'handoff.sock' 'com.cyou.pack.l2-handoff'; do
    grep -Fq "$contract" "$payload/app/headless.cjs" || fail "Engine bundle is missing L2 handoff contract string: $contract"
  done
  "$PYROOT/bin/python3" "$ROOT/runtime/l2-handoff/verify-electron.py" "$payload/Electron.app" >&2 ||
    fail "Electron cookie encryption fuse is not enabled; prepare a separate encrypted bundle first"
  codesign --verify --deep --strict "$payload/Electron.app" >&2 || fail "Electron bundle signature verification failed"
}

stage_hub() {
  local py="$1" dest="$2" files name
  files="$("$py" -ISB "$ROOT/installer/manager.py" --list-hub-files)"
  while IFS= read -r name; do
    cp "$ROOT/hub/$name" "$dest/$name"
  done <<< "$files"
}

[ "$#" -le 1 ] || fail "usage: build-dmg.sh [OUTPUT.dmg | --check-engine | --check-hub]"
if [ "${1:-}" = "--check-hub" ]; then
  # Exercise the exact production copy in a disposable directory. Do not
  # initialize in the DMG staging tree: init creates a DB and private token.
  CHECK="$(mktemp -d "${TMPDIR:-/tmp}/pack-hub-check.XXXXXX")"
  trap 'rm -rf "$CHECK"' EXIT
  PY="${PACK_PYTHON:-python3}"
  stage_hub "$PY" "$CHECK"
  HOME="$CHECK" "$PY" -ESB "$CHECK/hub.py" init
  exit 0
fi
if [ "${1:-}" != "--check-engine" ]; then
  [ ! -e "$OUT" ] && [ ! -L "$OUT" ] || fail "Output exists; choose a new path."
fi
[ -f "$ENGINE_LOCK" ] && [ ! -L "$ENGINE_LOCK" ] || fail "missing approved Engine lock: $ENGINE_LOCK (see installer/BUILDING.md)"
[ -x "$PYROOT/bin/python3" ] || fail "missing embedded Python runtime: $PYROOT/bin/python3 (set PACK_BUILD_PYTHON_ROOT)"

if [ "${1:-}" = "--check-engine" ]; then
  command -v codesign >/dev/null 2>&1 || fail "missing macOS build tool: codesign"
  ENGINE_COMMIT="$(check_engine "$ENGINE" "$ENGINE_LOCK")"
  printf 'Engine ready for packaging: %s\n' "$ENGINE_COMMIT"
  exit 0
fi

for cmd in rsync ditto codesign hdiutil swift git; do
  command -v "$cmd" >/dev/null 2>&1 || fail "missing macOS build tool: $cmd"
done
[ -d "$PYROOT/lib/python3.12" ] || fail "missing Python 3.12 standard library: $PYROOT/lib/python3.12"
[ -x "$VENV/bin/python" ] || fail "missing Hub build venv: $VENV/bin/python (set PACK_BUILD_VENV)"
[ -d "$VENV/lib/python3.12/site-packages" ] || fail "missing Hub venv site-packages: $VENV/lib/python3.12/site-packages"
"$PYROOT/bin/python3" -c 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 12) else 1)' || fail "embedded Python runtime must be 3.12"
"$VENV/bin/python" -c 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 12) else 1)' || fail "Hub build venv must use Python 3.12"
[ -f "$ROOT/installer/python-requirements.lock" ] || fail "missing Python dependency lock"
[ -f /usr/libexec/PlistBuddy ] || fail "missing /usr/libexec/PlistBuddy"
"$PYROOT/bin/python3" -c 'import sys; assert sys.version_info[:2] == (3,12)'
"$VENV/bin/python" -m pip freeze | sort | diff -u "$ROOT/installer/python-requirements.lock" -
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/pack-installer-stage.XXXXXX")"
PACK_COMMIT="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
cp "$ENGINE_LOCK" "$STAGE/engine.lock.json"
ENGINE_COMMIT="$(check_engine "$ENGINE" "$STAGE/engine.lock.json")"
ENGINE_VERSION="$("$PYROOT/bin/python3" -c 'import json,sys; print(json.load(open(sys.argv[1]))["engine_package_version"])' "$STAGE/engine.lock.json")"
cat > "$STAGE/BUILD-INFO.txt" <<EOF
Pack commit: $PACK_COMMIT
Engine source revision (declared in lock): $ENGINE_COMMIT
Engine payload: SHA-256 lock verified
Engine package version: $ENGINE_VERSION
L2 handoff contract: static marker check
Electron cookie encryption: enabled
Python runtime: 3.12
Built UTC: $(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
# Build the .app directly into the disposable staging directory. A clean
# clone has no app/Pack.app yet, and we must not delete a developer's bundle.
bash "$ROOT/installer/stage-release-app.sh" "$STAGE/Pack.app" "$PYROOT/bin/python3"
mkdir -p "$STAGE/python/bin" "$STAGE/python/lib/python3.12/site-packages" "$STAGE/hub" "$STAGE/engine/app"
rsync -a --exclude='site-packages' --exclude='__pycache__' "$PYROOT/lib/python3.12/" "$STAGE/python/lib/python3.12/"
rsync -a "$PYROOT/bin/python3.12" "$STAGE/python/bin/"
ln -s python3.12 "$STAGE/python/bin/python3"
rsync -a --exclude='pip' --exclude='pip-*' --exclude='__pycache__' "$VENV/lib/python3.12/site-packages/" "$STAGE/python/lib/python3.12/site-packages/"
stage_hub "$PYROOT/bin/python3" "$STAGE/hub"
for f in headless.cjs gateway-page.js package.json; do cp "$ENGINE/app/$f" "$STAGE/engine/app/$f"; done
ditto "$ENGINE/Electron.app" "$STAGE/engine/Electron.app"
check_engine "$STAGE/engine" "$STAGE/engine.lock.json" >/dev/null
/usr/libexec/PlistBuddy -c 'Add :PackInstallerMarker string com.cyou.pack.installer.v1' "$STAGE/Pack.app/Contents/Info.plist"
codesign --force --sign - "$STAGE/Pack.app" >/dev/null
codesign --verify --deep --strict "$STAGE/Pack.app"
for f in manager.py install.command uninstall.command README.txt python-requirements.lock; do cp "$ROOT/installer/$f" "$STAGE/$f"; done
ln -s /Applications "$STAGE/Applications"
# The hub and engine payload must contain no user databases, tokens or sessions.
if find "$STAGE/hub" "$STAGE/engine" \( -name 'pack.db*' -o -name 'Cookies' -o -name 'vault.json' -o -name '.dispatcher_token' -o -name '*.sqlite*' -o -name 'Partitions' \) -print | grep -q .; then echo 'Unexpected user data in payload.' >&2; exit 1; fi
env -i HOME="$STAGE" PATH=/nonexistent PYTHONNOUSERSITE=1 "$STAGE/python/bin/python3" -c 'import fastmcp,sqlite3,ssl; assert fastmcp.__version__ == "4.1.8"'
mkdir -p "$(dirname "$OUT")"
hdiutil create -srcfolder "$STAGE" -volname 'Pack 本地版' -format UDZO "$OUT"
printf 'Built %s\nStaging directory: %s\n' "$OUT" "$STAGE"
