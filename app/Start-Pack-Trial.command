#!/bin/bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
PYTHON="$(command -v python3.12 || true)"
if [ -z "$PYTHON" ]; then
  for candidate in /opt/homebrew/bin/python3.12 /Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12; do
    if [ -x "$candidate" ]; then
      PYTHON="$candidate"
      break
    fi
  done
fi
if [ -z "$PYTHON" ]; then
  if [ "${1:-}" = "--doctor" ]; then echo 'PACK_TRIAL_DOCTOR=BLOCKED' >&2; fi
  echo '需要 Python 3.12。请在测试账户准备好后再次打开 Start-Pack-Trial.command。' >&2
  exit 1
fi
exec "$PYTHON" -I "$HERE/trial-launch.py" "$@"
