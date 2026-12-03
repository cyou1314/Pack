#!/bin/bash
set -euo pipefail
HUB="$HOME/.pack/local-hub"
for label in com.pack.local-hub com.pack.local-watch com.pack.local-backup; do
  plist="$HOME/Library/LaunchAgents/$label.plist"
  if launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then launchctl bootout "gui/$(id -u)/$label"; fi
  if [ -f "$plist" ]; then rm "$plist"; fi
done
# Keep the program-only removal list synchronized with install-local.sh.
HUB_PROGRAM_FILES=(hub.py room_watch.py backup-db.sh verify-backup.sh collaboration_policy.py collaboration_store.py collaboration_legacy_v1.py collaboration_task_adapter.py collaboration_dispatch.py collaboration_guard.py collaboration_context.py collaboration_migrate.py collaboration_connection_binding.py collaboration_identity_inventory.py collaboration_compact_handoff.py collaboration_handoff_migration.py agent_execution_control.py registry_binding_migration.py registry_claim_capacity.py agent_registry_shadow.py registry_offline_chain.py registry_v1_port.py registry_v2_v3_port.py registry_task_refs.py registry_ddl_compare.py registry_event_v4_v5_port.py registry_consumer_v6_port.py registry_session_v7_port.py)
for name in "${HUB_PROGRAM_FILES[@]}"; do
  if [ -f "$HUB/$name" ] || [ -L "$HUB/$name" ]; then rm "$HUB/$name"; fi
done
# Remove only the service venv. Never remove the data directory or its contents.
/usr/bin/python3 - "$HUB/.venv" <<'PY'
import os, shutil, sys
path=sys.argv[1]
if os.path.islink(path): os.unlink(path)
elif os.path.isdir(path): shutil.rmtree(path)
PY
printf 'Agents and service files removed. Data preserved at %s (including pack.db, attachments and backups).\n' "$HUB"
