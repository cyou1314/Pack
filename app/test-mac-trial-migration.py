#!/usr/bin/env python3
"""Rehearse the published older Hub's trial data on the matching successor kit."""
import asyncio
import contextlib
import json
import os
import runpy
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path

FAMILY = "a" * 32
VERSION = FAMILY + ":1@" + "b" * 40 + "~29387451"
OPERATION = "c" * 32
FORM = "Migration fixture: preserve the exact submitted form."
LOCAL_FILES = {
    "Agents/fixture-journal.json": b'{"execution":"fixture","status":"outcomeUnknown"}\n',
    "attachments/fixture.txt": b"Preserve this attachment across trial versions.\n",
}


def run_command(kit, *args):
    return subprocess.run([str(kit / "Start-Pack-Trial.command"), *map(str, args)],
                          capture_output=True, text=True, timeout=100)


def probe_launch(kit, *, owned):
    # Run the shipped CLI, bundle validation and locks. Never actually open
    # an App or spawn a Hub for this negative/unknown-start test.
    script = """
import runpy, sys
path, owned = sys.argv[1:]
main = runpy.run_path(path)["main"]
def trap(*args, **kwargs):
    raise RuntimeError("fixture intercepted launch before starting any process")
namespace = main.__globals__
if owned == "yes":
    namespace["launch"] = trap
else:
    namespace["hub_python"] = trap
sys.argv = [path]
sys.exit(main())
"""
    return subprocess.run([sys.executable, "-I", "-B", "-c", script,
                           str(kit / "trial-launch.py"), "yes" if owned else "no"],
                          capture_output=True, text=True, timeout=100)


async def add_form(trial, workspace, original):
    config = trial["settings"](workspace)
    rid = original["room_id"]
    async with trial["client"](config["ownerToken"]) as owner:
        await trial["call"](owner, "collaboration_extension_set", {
            "room_id": rid, "family_id": FAMILY, "workflow_ref": VERSION,
        })
        posted = await trial["call"](owner, "collaboration_extension_input", {
            "room_id": rid, "workflow_ref": VERSION, "operation_id": OPERATION, "body": FORM,
        })
    return posted["message_id"]


async def verify_same_work(trial, workspace, original, message_id):
    config = trial["settings"](workspace)
    async with trial["client"](config["ownerToken"]) as owner:
        for step in original["steps"]:
            readback = await trial["call"](owner, "collaboration_run_get", {
                "task_id": step["task_id"], "room_id": original["room_id"],
            })
            assert readback["run"] == original
        receipt = await trial["call"](owner, "collaboration_extension_submissions", {
            "room_id": original["room_id"], "lookup_operation_id": OPERATION,
        })
        assert receipt["submission"] == {"message_id": message_id, "workflow_ref": VERSION, "operation_id": OPERATION}
        scope = receipt["submission_scope"]
        releases = await trial["call"](owner, "collaboration_extension_list", {
            "room_id": original["room_id"], "include_submission_scope": True,
        })
        active = next(x for x in releases["extensions"] if x["family_id"] == FAMILY)
        assert releases["scoped_release_version"] == 2 and active["active_ref"] == VERSION
        assert active["release_revision"] == 1  # Backfilled once from the legacy package.
        repeated = await trial["call"](owner, "collaboration_extension_input_v1", {
            "room_id": original["room_id"], "workflow_ref": VERSION, "operation_id": OPERATION, "body": FORM,
            "expected_instance_id": scope["instance_id"], "expected_owner_id": scope["owner_id"],
        })
        assert repeated["message_id"] == message_id
        assert repeated["operation_id"] == OPERATION and repeated["submission_scope"] == scope
        assert original["calls_used"] == 0


def main():
    kit, legacy = (Path(value).resolve(strict=True) for value in sys.argv[1:3])
    old_revision = (legacy / "SOURCE-REVISION").read_text().strip()
    new_revision = (kit / "Hub/SOURCE-REVISION").read_text().strip()
    runner = runpy.run_path(str(kit / "trial-launch.py"))
    run_hub = runner["running_hub"]
    trial = runpy.run_path(str(Path(__file__).with_name("test-mac-trial-zero-cost.py")))
    with tempfile.TemporaryDirectory(prefix="pack-cross-version-") as directory:
        root = Path(directory).resolve()
        old_kit = root / "previous trial"
        old_kit.mkdir()
        workspace = old_kit / "Pack-Trial"
        old_runtime = old_kit / ".trial-runtime"
        old_runtime.mkdir(mode=0o700)
        new_kit = root / "upgraded trial"
        shutil.copytree(kit, new_kit)
        new_runtime = new_kit / ".trial-runtime"
        new_runtime.mkdir(mode=0o700)
        python = runner["hub_python"](new_runtime, new_kit / "Hub/requirements-trial.lock")
        log = root / "hub.log"
        with run_hub(sys.executable, legacy, workspace, log):
            original = asyncio.run(trial["reserve"](workspace))
            message_id = asyncio.run(add_form(trial, workspace, original))
        for relative, data in LOCAL_FILES.items():
            file = workspace / relative
            file.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            file.write_bytes(data)
        configuration = (workspace / "config.json").read_bytes()
        identity = (workspace / ".pack-trial-id").read_bytes()
        original_database = (workspace / "pack.db").read_bytes()

        with runner["lock_runtime"](old_runtime):
            blocked = run_command(new_kit, "--upgrade-from", workspace)
            assert blocked.returncode == 1 and "已经在运行" in blocked.stderr, blocked.stderr
        assert (workspace / "pack.db").read_bytes() == original_database

        # Interrupt after preparing and journaling the copy, before publishing.
        upgrade = runpy.run_path(str(new_kit / "trial-upgrade.py"))
        hub = runpy.run_path(str(new_kit / "Hub/mac-trial.py"))

        def prepare(copy):
            subprocess.run([python, "-B", "-E", "-s", new_kit / "Hub/mac-trial.py",
                            "--prepare-upgrade", copy], check=True)

        def stop_before_exchange(_copy, _workspace):
            raise RuntimeError("fixture interruption")

        try:
            with runner["lock_runtime"](new_runtime), runner["lock_runtime"](old_runtime):
                upgrade["upgrade"](new_kit, new_runtime, workspace, new_revision, None,
                                   dict(hub, exchange_workspaces=stop_before_exchange), prepare)
        except RuntimeError as error:
            assert str(error) == "fixture interruption"
        else:
            raise AssertionError("expected interruption")
        assert (workspace / ".pack-trial-revision").read_text().strip() == old_revision
        assert (workspace / "pack.db").read_bytes() == original_database
        pending = upgrade["read_state"](new_runtime, new_revision, hub["private_file"])
        assert pending and pending.backup.is_dir()
        assert (pending.backup / ".pack-trial-revision").read_text().strip() == new_revision

        # The old launcher can legitimately record work after COPY but before
        # EXCHANGE. Retry through the shipped command, not a mocked publisher.
        journal = new_runtime / upgrade["STATE"]
        original_record = journal.read_bytes()
        old_tree = upgrade["workspace_digest"](workspace)
        staged_tree = upgrade["workspace_digest"](pending.backup)

        def refuse_changed_retry(file, changed):
            saved = file.read_bytes()
            stat = file.stat()
            assert saved != changed
            file.write_bytes(changed)
            os.utime(file, ns=(stat.st_atime_ns, stat.st_mtime_ns))
            before_live = upgrade["workspace_digest"](workspace)
            before_staged = upgrade["workspace_digest"](pending.backup)
            before_record = journal.read_bytes()
            refused = run_command(new_kit, "--upgrade-from", workspace)
            assert refused.returncode == 1 and "未切换工作区" in refused.stderr, refused.stderr
            assert upgrade["workspace_digest"](workspace) == before_live
            assert upgrade["workspace_digest"](pending.backup) == before_staged
            assert journal.read_bytes() == before_record
            assert file.read_bytes() == changed
            file.write_bytes(saved)  # Restore only the synthetic fixture between cases.

        db_copy = root / "later-receipt.sqlite"
        db_copy.write_bytes(original_database)
        with contextlib.closing(sqlite3.connect(db_copy)) as db:
            db.execute("PRAGMA journal_mode=DELETE")
            db.execute("CREATE TABLE fixture_later_receipt (receipt TEXT)")
            db.execute("INSERT INTO fixture_later_receipt VALUES ('new-old-kit-receipt')")
            db.commit()
        refuse_changed_retry(workspace / "pack.db", db_copy.read_bytes())
        note = "attachments/fixture.txt"
        same_size = b"X" + LOCAL_FILES[note][1:]
        refuse_changed_retry(workspace / note, same_size)
        refuse_changed_retry(pending.backup / note, same_size)
        unpinned = json.loads(original_record)
        del unpinned["source_digest"], unpinned["prepared_digest"]
        refuse_changed_retry(journal, json.dumps(unpinned).encode())
        assert upgrade["workspace_digest"](workspace) == old_tree
        assert upgrade["workspace_digest"](pending.backup) == staged_tree
        assert journal.read_bytes() == original_record
        print("PASS upgrade retry guard: later SQLite receipt, same-size attachment, "
              "changed prepared copy and unpinned handover blocked; both trees and record retained")

        # Two extractions of the exact same release do not share upgrade
        # ownership. B completes the switch while A has only prepared it.
        other_kit = root / "competing kit same revision"
        shutil.copytree(kit, other_kit)
        other = run_command(other_kit, "--upgrade-from", workspace)
        assert other.returncode == 0, other.stderr
        other_runtime = other_kit / ".trial-runtime"
        other_state = upgrade["read_state"](other_runtime, new_revision, hub["private_file"])
        assert other_state.transaction_id != pending.transaction_id
        live_tree = upgrade["workspace_digest"](workspace)
        b_original = upgrade["workspace_digest"](other_state.backup)
        b_journal = (other_runtime / upgrade["STATE"]).read_bytes()
        for blocked in (
            run_command(new_kit, "--upgrade-from", workspace),
            run_command(new_kit, "--doctor"),
            probe_launch(new_kit, owned=False),
            run_command(new_kit, "--rollback-upgrade"),
        ):
            assert blocked.returncode == 1 and "不属于这份试用包" in blocked.stderr, blocked.stderr
            assert "fixture intercepted launch" not in blocked.stderr
        try:
            upgrade["mark_opened"](workspace, new_runtime, new_revision, pending, hub)
        except ValueError as error:
            assert "不属于这份试用包" in str(error)
        else:
            raise AssertionError("stale extraction marked another handover as opened")
        assert upgrade["workspace_digest"](workspace) == live_tree
        assert upgrade["workspace_digest"](pending.backup) == staged_tree
        assert upgrade["workspace_digest"](other_state.backup) == b_original == old_tree
        assert journal.read_bytes() == original_record
        assert (other_runtime / upgrade["STATE"]).read_bytes() == b_journal
        own_diagnostic = run_command(other_kit, "--doctor")
        assert own_diagnostic.returncode == 0 and "PACK_TRIAL_DOCTOR=READY" in own_diagnostic.stdout, own_diagnostic.stderr
        # Same revision and instance alone must not authorize restoring a
        # modified old backup belonging to the otherwise legitimate owner.
        old_note = other_state.backup / "attachments/fixture.txt"
        saved_note = old_note.read_bytes()
        changed_note = b"X" + saved_note[1:]
        old_note.write_bytes(changed_note)
        blocked_rollback = run_command(other_kit, "--rollback-upgrade")
        assert blocked_rollback.returncode == 1 and "旧版备份已变化" in blocked_rollback.stderr, blocked_rollback.stderr
        assert old_note.read_bytes() == changed_note
        assert upgrade["workspace_digest"](workspace) == live_tree
        old_note.write_bytes(saved_note)
        own_rollback = run_command(other_kit, "--rollback-upgrade")
        assert own_rollback.returncode == 0, own_rollback.stderr
        assert upgrade["workspace_digest"](workspace) == old_tree
        print("PASS upgrade ownership: same release, separate packages; stale doctor/launch/retry/rollback blocked; "
              "owner rollback kept both workspaces")

        def confirm_migration():
            adopted = run_command(new_kit, "--upgrade-from", workspace)
            assert adopted.returncode == 0, adopted.stderr
            assert (workspace / ".pack-trial-revision").read_text().strip() == new_revision
            assert (workspace / ".pack-trial-id").read_bytes() == identity
            assert (workspace / "config.json").read_bytes() == configuration
            for relative, data in LOCAL_FILES.items():
                assert (workspace / relative).read_bytes() == data
            diagnostic = run_command(new_kit, "--doctor")
            assert diagnostic.returncode == 0 and "PACK_TRIAL_DOCTOR=READY" in diagnostic.stdout, diagnostic.stderr

        confirm_migration()
        assert (pending.backup / "pack.db").read_bytes() == original_database
        old_blocked = subprocess.run([sys.executable, "-B", "-E", "-s", legacy / "mac-trial.py", workspace],
                                     capture_output=True, text=True, timeout=15)
        assert old_blocked.returncode == 1 and "another candidate" in old_blocked.stderr

        reverted = run_command(new_kit, "--rollback-upgrade")
        assert reverted.returncode == 0, reverted.stderr
        assert (workspace / ".pack-trial-revision").read_text().strip() == old_revision
        assert (workspace / "pack.db").read_bytes() == original_database
        assert not os.path.lexists(new_runtime / upgrade["STATE"])
        confirm_migration()
        # The real startup path records an attempt before the process boundary.
        # Even if it never reports ready, normal rollback must not hide new work.
        interrupted_start = probe_launch(new_kit, owned=True)
        assert interrupted_start.returncode == 1 and "fixture intercepted launch" in interrupted_start.stderr
        state = upgrade["read_state"](new_runtime, new_revision, hub["private_file"])
        assert state.opening and not state.opened
        uncertain_rollback = run_command(new_kit, "--rollback-upgrade")
        assert uncertain_rollback.returncode == 1 and "结果未确认" in uncertain_rollback.stderr, uncertain_rollback.stderr
        assert (state.backup / "pack.db").read_bytes() == original_database
        assert (workspace / hub["UPGRADE_TRANSACTION"]).read_text().strip() == state.transaction_id
        print("PASS upgrade startup fence: recorded before Hub start; uncertain launch stops rollback without "
              "claiming successful opening")
        transaction_name = hub["UPGRADE_TRANSACTION"]
        with runner["lock_runtime"](new_runtime), runner["lock_runtime"](old_runtime):
            upgrade["mark_opened"](workspace, new_runtime, new_revision, state, hub)
            with run_hub(python, new_kit / "Hub", workspace, log):
                asyncio.run(verify_same_work(trial, workspace, original, message_id))
                raw = asyncio.run(trial["export"](workspace))
        assert transaction_name.encode() not in raw and state.transaction_id.encode() not in raw
        stopped = run_command(new_kit, "--rollback-upgrade")
        assert stopped.returncode == 1 and "新回执" in stopped.stderr, stopped.stderr
        assert (state.backup / "pack.db").read_bytes() == original_database
        assert (workspace / ".pack-trial-revision").read_text().strip() == new_revision
        # Exercise the real restore exchange after an older empty workspace
        # was upgraded. Its local marker must survive; the source's cannot
        # enter a backup or override the destination's upgrade ownership.
        older_empty = root / "empty old kit" / "Pack-Trial"
        older_empty.parent.mkdir()
        with run_hub(sys.executable, legacy, older_empty, log):
            pass
        restored_kit = root / "new kit full restore"
        shutil.copytree(kit, restored_kit)
        adopted = run_command(restored_kit, "--upgrade-from", older_empty)
        assert adopted.returncode == 0, adopted.stderr
        restore_runtime = restored_kit / ".trial-runtime"
        ownership = upgrade["read_state"](restore_runtime, new_revision, hub["private_file"])
        local_marker = (older_empty / transaction_name).read_bytes()
        assert local_marker == (ownership.transaction_id + "\n").encode()
        assert ownership.transaction_id != state.transaction_id
        source_doc = json.loads(raw)
        expected_titles = sorted((r["id"], r["title"]) for r in source_doc["tables"]["tasks"])
        assert expected_titles
        launch_attempt = probe_launch(restored_kit, owned=True)
        assert launch_attempt.returncode == 1 and "fixture intercepted launch" in launch_attempt.stderr
        ownership = upgrade["read_state"](restore_runtime, new_revision, hub["private_file"])
        assert ownership.opening and not ownership.opened
        forged = {**source_doc, transaction_name: state.transaction_id}
        trial["stage"](older_empty, json.dumps(forged).encode())
        with run_hub(python, restored_kit / "Hub", older_empty, log):
            assert (older_empty / ".pack-restore-error").read_text() == "invalid"
            assert not (older_empty / ".pack-restore-receipt").exists()
            assert (older_empty / transaction_name).read_bytes() == local_marker
        trial["stage"](older_empty, raw)
        with run_hub(python, restored_kit / "Hub", older_empty, log):
            assert (older_empty / ".pack-restore-receipt").is_file()
            assert (older_empty / transaction_name).read_bytes() == local_marker
            with contextlib.closing(sqlite3.connect(older_empty / "pack.db")) as restored_db:
                assert restored_db.execute("SELECT id,title FROM tasks ORDER BY id").fetchall() == expected_titles
            upgrade["mark_opened"](older_empty, restore_runtime, new_revision, ownership, hub)
        relaunch = run_command(restored_kit, "--doctor")
        assert relaunch.returncode == 0 and "PACK_TRIAL_DOCTOR=READY" in relaunch.stdout, relaunch.stderr
        assert (older_empty / transaction_name).read_bytes() == local_marker
        assert (ownership.backup / ".pack-trial-revision").read_text().strip() == old_revision
        print("PASS upgraded full restore: forged ownership rejected; real swap kept destination mark and data; "
              "startup recorded and subsequent doctor ready")
    print("PASS migration: previous Hub data, interrupted switch retry, old-version fence, pre-open rollback, same task and form receipt, and retained backup")


if __name__ == "__main__":
    main()
