#!/bin/bash
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HUB="$HOME/.pack/local-hub"
AGENTS="$HOME/Library/LaunchAgents"
PYTHON="${PACK_PYTHON:-python3}"
"$PYTHON" -c 'import sys; assert sys.version_info >= (3,10), "Python 3.10+ is required"'
mkdir -p "$HUB" "$AGENTS"
chmod 700 "$HUB"
if [ ! -x "$HUB/.venv/bin/python" ]; then "$PYTHON" -m venv "$HUB/.venv"; fi
"$HUB/.venv/bin/python" -m pip install 'fastmcp==4.1.8'
# Exact program-only payload; keep parity with the DMG and manager.
HUB_PROGRAM_FILES=(hub.py room_watch.py backup-db.sh verify-backup.sh collaboration_policy.py collaboration_store.py collaboration_legacy_v1.py collaboration_task_adapter.py collaboration_dispatch.py collaboration_guard.py collaboration_context.py collaboration_migrate.py collaboration_connection_binding.py collaboration_identity_inventory.py collaboration_compact_handoff.py collaboration_handoff_migration.py agent_execution_control.py registry_binding_migration.py registry_claim_capacity.py agent_registry_shadow.py registry_offline_chain.py registry_v1_port.py registry_v2_v3_port.py registry_task_refs.py registry_ddl_compare.py registry_event_v4_v5_port.py registry_consumer_v6_port.py registry_session_v7_port.py)
for f in "${HUB_PROGRAM_FILES[@]}"; do
  [ -f "$ROOT/hub/$f" ] && [ ! -L "$ROOT/hub/$f" ] || { echo "Missing or unsafe Hub program file: $f" >&2; exit 1; }
done
for f in "${HUB_PROGRAM_FILES[@]}"; do cp "$ROOT/hub/$f" "$HUB/$f"; done
if [ -f "$HUB/pack.db" ] && [ ! -s "$HUB/.dispatcher_token" ]; then echo 'Existing database has no dispatcher token; refusing to initialize.' >&2; exit 1; fi
"$HUB/.venv/bin/python" "$HUB/hub.py" init
chmod 600 "$HUB/.dispatcher_token"
mkdir -p "$HUB/attachments"
"$HUB/.venv/bin/python" - "$ROOT/local" "$HUB" "$AGENTS" <<'PY'
import pathlib,sys,xml.sax.saxutils
src,hub,dst=map(pathlib.Path,sys.argv[1:]); esc=xml.sax.saxutils.escape
for name in ('com.pack.local-hub','com.pack.local-watch','com.pack.local-backup'):
    text=(src/(name+'.plist')).read_text().replace('__HUB__',esc(str(hub))).replace('__PYTHON__',esc(str(hub/'.venv/bin/python')))
    (dst/(name+'.plist')).write_text(text)
PY
for label in com.pack.local-hub com.pack.local-watch com.pack.local-backup; do
  plutil -lint "$AGENTS/$label.plist" >/dev/null
  if ! launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then launchctl bootstrap "gui/$(id -u)" "$AGENTS/$label.plist"; fi
done
echo "Local hub installed at $HUB; listening on 127.0.0.1:8794."
