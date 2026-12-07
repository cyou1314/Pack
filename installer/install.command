#!/bin/bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
case "$#:${1:-}" in
  0:) OPERATION=install ;;
  1:--check) OPERATION=check ;;
  *) echo "Usage: install.command [--check]" >&2; exit 2 ;;
esac
exec "$DIR/python/bin/python3" -I -B "$DIR/manager.py" "$OPERATION"
