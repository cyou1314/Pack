#!/bin/bash
# Internal DMG staging step. Trial builds call app/make-bundle.sh directly.
set -euo pipefail
[ "$#" -eq 2 ] || { echo "Expected a new .app path and build Python." >&2; exit 2; }
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
unset PACK_TRIAL_REVISION
bash "$ROOT/app/make-bundle.sh" "$1"

# Fail before copying other payloads or making an installer, even if the
# app builder later starts taking trial settings from another source.
"$2" -ISB - "$1" <<'PY'
from pathlib import Path
import plistlib
import sys

app = Path(sys.argv[1])
contents = app / "Contents"
plist = contents / "Info.plist"
resources = contents / "Resources"
helper = resources / "freefall-preview.py"
if (any(p.is_symlink() or not p.is_dir() for p in (app, contents, resources))
        or plist.is_symlink() or not plist.is_file()):
    raise SystemExit("Invalid release App layout")
with plist.open("rb") as stream:
    info = plistlib.load(stream)
if (not isinstance(info, dict) or info.get("CFBundleIdentifier") != "com.cyou.pack"
        or "PackTrialRevision" in info or helper.exists() or helper.is_symlink()):
    raise SystemExit("Refusing non-release App in DMG")
PY
