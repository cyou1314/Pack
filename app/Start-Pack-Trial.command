#!/bin/bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
PYTHON=""
select_python() {
  local candidate="$1" build
  # An existing absolute interpreter from the same three supported sources only.
  # A valid symlink is normal for Homebrew; never execute PATH aliases/functions.
  [[ "$candidate" == /* && "${candidate##*/}" == python3.12 && -f "$candidate" && -x "$candidate" ]] || return 1
  build="$("$candidate" -I -S -B -c 'import os, sys; print("{}:{}.{}:{}".format(sys.platform, sys.version_info[0], sys.version_info[1], os.uname().machine))' 2>/dev/null)" || return 1
  [[ "$build" == "darwin:3.12:arm64" ]] || return 1
  PYTHON="$candidate"
}

PATH_PYTHON="$(builtin type -P python3.12 2>/dev/null || true)"
if ! select_python "$PATH_PYTHON"; then
  for candidate in "/opt/homebrew/bin/python3.12" "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12"; do
    if [[ "$candidate" != "$PATH_PYTHON" ]] && select_python "$candidate"; then
      break
    fi
  done
fi
if [ -z "$PYTHON" ]; then
  if [ "${1:-}" = "--doctor" ]; then echo 'PACK_TRIAL_DOCTOR=BLOCKED' >&2; fi
  echo 'PYTHON_3_12_ARM64_REQUIRED: 需要原生 ARM64 Python 3.12；启动器不会下载或安装 Python。' >&2
  exit 1
fi
exec "$PYTHON" -I "$HERE/trial-launch.py" "$@"
