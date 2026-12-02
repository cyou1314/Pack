import os
import sqlite3
import tempfile
import unittest

from collaboration_store import (
    claim_step,
    expire_due as expire_store_due,
    initialize as initialize_store,
    write_transaction,
)
from collaboration_task_adapter import (
    cancel_run_with_tasks,
    create_run_with_tasks,
    expire_due_with_tasks,
    initialize as initialize_task_adapter,
    task_links_snapshot,
)


PRIVATE_SOURCE = "private owner request must never be copied into task content"


class CollaborationTaskAdapterTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = os.path.join(self.tmp.name, "hub.db")
        self.conn = sqlite3.connect(self.path, timeout=10)
        self.conn.row_factory = sqlite3.Row
        self.conn.execute("PRAGMA foreign_keys=ON")
        self.conn.execute("PRAGMA busy_timeout=10000")
        self.seed_base_schema()
        initialize_store(self.conn)
        initialize_task_adapter(self.conn)
        self.eligible = {2, 3, 4, 5}

    def seed_base_schema(self):
        self.conn.executescript("""
            CREATE TABLE members(
                id INTEGER PRIMARY KEY, name TEXT UNIQUE NOT NULL,
                role TEXT NOT NULL, removed_at REAL, kind TEXT,
                bound_room_id INTEGER, access_mode TEXT);
            CREATE TABLE rooms(id INTEGER PRIMARY KEY, archived_at REAL);
            CREATE TABLE messages(
                id INTEGER PRIMARY KEY, room_id INTEGER NOT NULL,
                author_id INTEGER NOT NULL, kind TEXT NOT NULL,
                body TEXT NOT NULL, task_id INTEGER, created_at REAL NOT NULL,
                deleted_at REAL, edited_at REAL);
            CREATE TABLE hub_settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE tasks(
                id INTEGER PRIMARY KEY, room_id INTEGER NOT NULL,
                title TEXT NOT NULL, body TEXT NOT NULL,
                created_by INTEGER NOT NULL, assignee INTEGER, status TEXT NOT NULL,
                claim_token TEXT, lease_expires REAL,
                attempts INTEGER NOT NULL DEFAULT 0, result TEXT, envelope TEXT,
                review_note TEXT, fail_class TEXT, next_claim_at REAL, sched_at REAL,
                urgent INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL, updated_at REAL NOT NULL);
            CREATE TABLE audit(
                id INTEGER PRIMARY KEY, ts REAL NOT NULL, actor TEXT NOT NULL,
                action TEXT NOT NULL, detail TEXT, task_id INTEGER);
            INSERT INTO members VALUES
                (1,'owner','member',NULL,NULL,NULL,'full'),
                (2,'agent-a','member',NULL,NULL,NULL,'full'),
                (3,'agent-b','member',NULL,NULL,NULL,'full'),
                (4,'agent-c','member',NULL,NULL,NULL,'full'),
                (5,'agent-d','member',NULL,NULL,NULL,'full');
            INSERT INTO rooms VALUES(10,NULL);
            INSERT INTO messages
                (id,room_id,author_id,kind,body,task_id,created_at,deleted_at,edited_at)
                VALUES(20,10,1,'chat','private owner request must never be copied into task content',
                       NULL,1,NULL,NULL);
            INSERT INTO messages
                (id,room_id,author_id,kind,body,task_id,created_at,deleted_at,edited_at)
                VALUES(21,10,1,'chat','second private request',NULL,2,NULL,NULL);
        """)

    def args(self, **overrides):
        values = dict(
            room_id=10,
            source_message_id=20,
            owner_id=1,
            actor_role="owner",
            mode="team",
            eligible_member_ids=self.eligible,
            leader_id=2,
            worker_ids=(3, 4),
            reviewer_id=5,
            max_calls=4,
            deadline=100,
        )
        values.update(overrides)
        return values

    def create(self, **overrides):
        args = self.args(**overrides)
        now = args.pop("now", 1)
        return create_run_with_tasks(self.conn, now=now, **args)

    def test_one_blocked_native_task_per_step_and_no_source_content_copy(self):
        with write_transaction(self.conn):
            run_id, task_ids = self.create()
        snapshot = task_links_snapshot(self.conn, run_id)
        self.assertEqual(set(task_ids), {step["key"] for step in snapshot["steps"]})
        self.assertEqual(
            {step["key"]: step["task_id"] for step in snapshot["steps"]},
            task_ids,
        )
        rows = self.conn.execute(
            "SELECT id,title,body,created_by,assignee,status,fail_class "
            "FROM tasks ORDER BY id"
        ).fetchall()
        self.assertEqual(len(rows), len(snapshot["steps"]))
        self.assertTrue(all(row["status"] == "blocked" for row in rows))
        self.assertTrue(all(row["fail_class"] == "collaboration_hold" for row in rows))
        self.assertTrue(all(row["created_by"] == 1 for row in rows))
        self.assertNotIn(PRIVATE_SOURCE, " ".join(row["body"] for row in rows))
        self.assertTrue(all("Execution is disabled" in row["body"] for row in rows))
        self.assertEqual(
            self.conn.execute(
                "SELECT COUNT(*) FROM messages WHERE kind='task_card'"
            ).fetchone()[0],
            len(rows),
        )
        self.assertEqual(
            self.conn.execute(
                "SELECT COUNT(*) FROM audit WHERE action='collaboration_task_reserve'"
            ).fetchone()[0],
            len(rows),
        )

    def test_canonical_reservations_do_not_enter_legacy_hub_bridge(self):
        import hub

        with write_transaction(self.conn):
            run_id, task_ids = self.create()
            self.assertTrue(hub._canonical_collaboration_present(self.conn))
            self.assertEqual(hub._collaboration_link(self.conn, task_ids["work-0"]), run_id)
            with self.assertRaisesRegex(ValueError, "use owner collaboration_run_cancel"):
                hub._collaboration_stop(self.conn, run_id, "cancelled",
                                        "dispatcher", "legacy_task_cancel", 2)
        # The legacy sweep must not call its incompatible stop/guard helpers.
        self.assertEqual(hub._collaboration_sweep(self.conn, 101), 0)
        self.assertEqual(task_links_snapshot(self.conn, run_id)["status"], "active")
        with write_transaction(self.conn):
            self.assertEqual(expire_due_with_tasks(self.conn, now=101), 1)
        self.assertEqual(task_links_snapshot(self.conn, run_id)["status"], "expired")
        self.assertTrue(all(row[0] == "cancelled" for row in
            self.conn.execute("SELECT status FROM tasks")))

    def test_canonical_member_removal_cancels_held_run_atomically(self):
        import hub

        with write_transaction(self.conn):
            run_id, _ = self.create()
        with self.assertRaises(RuntimeError):
            with write_transaction(self.conn):
                hub._collaboration_remove_member(self.conn, 3, "dispatcher", 2)
                raise RuntimeError("injected member removal failure")
        self.assertEqual(task_links_snapshot(self.conn, run_id)["status"], "active")
        self.assertTrue(all(row[0] == "blocked" for row in
            self.conn.execute("SELECT status FROM tasks")))
        with write_transaction(self.conn):
            hub._collaboration_remove_member(self.conn, 3, "dispatcher", 2)
        self.assertEqual(task_links_snapshot(self.conn, run_id)["status"], "failed")
        self.assertTrue(all(row[0] == "cancelled" for row in
            self.conn.execute("SELECT status FROM tasks")))

    def test_create_is_idempotent_without_duplicate_tasks_or_cards(self):
        with write_transaction(self.conn):
            run_id, first = self.create()
        with write_transaction(self.conn):
            replay_id, second = self.create()
        self.assertEqual(run_id, replay_id)
        self.assertEqual(first, second)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM tasks").fetchone()[0], 4)
        self.assertEqual(
            self.conn.execute(
                "SELECT COUNT(*) FROM messages WHERE kind='task_card'"
            ).fetchone()[0],
            4,
        )

    def test_ledger_only_claim_and_legacy_task_mutations_fail_closed(self):
        with write_transaction(self.conn):
            run_id, task_ids = self.create()
        with write_transaction(self.conn):
            self.assertIsNone(claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=2,
            ))
        task_id = next(iter(task_ids.values()))
        for sql in (
            "UPDATE tasks SET status='open' WHERE id=?",
            "UPDATE tasks SET assignee=3 WHERE id=?",
            "UPDATE tasks SET title='rewritten' WHERE id=?",
            "UPDATE tasks SET urgent=1 WHERE id=?",
            "DELETE FROM tasks WHERE id=?",
            "UPDATE collaboration_task_links SET task_id=task_id WHERE task_id=?",
            "DELETE FROM collaboration_task_links WHERE task_id=?",
        ):
            with self.subTest(sql=sql):
                with self.assertRaisesRegex(
                    sqlite3.IntegrityError,
                    "collaboration-managed task" if sql.startswith(("UPDATE tasks", "DELETE FROM tasks"))
                    else "collaboration task links are immutable",
                ):
                    self.conn.execute(sql, (task_id,))
                self.conn.rollback()
        self.assertEqual(
            self.conn.execute(
                "SELECT status FROM tasks WHERE id=?", (task_id,)
            ).fetchone()[0],
            "blocked",
        )

    def test_linked_claim_after_source_edit_cancels_and_syncs_tasks(self):
        with write_transaction(self.conn):
            run_id, task_ids = self.create()
            self.conn.execute(
                "UPDATE messages SET edited_at=2 WHERE id=20"
            )
        with write_transaction(self.conn):
            self.assertIsNone(claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=3,
            ))
        self.assertEqual(
            self.conn.execute(
                "SELECT status FROM collaboration_runs WHERE id=?", (run_id,)
            ).fetchone()[0],
            "cancelled",
        )
        self.assertTrue(all(
            row[0] == "cancelled" for row in self.conn.execute(
                "SELECT status FROM tasks WHERE id IN (%s)" %
                ",".join("?" for _ in task_ids),
                tuple(task_ids.values()),
            )
        ))

    def test_owner_cancel_and_task_cancellation_are_atomic(self):
        with write_transaction(self.conn):
            run_id, task_ids = self.create()
        with write_transaction(self.conn):
            changed = cancel_run_with_tasks(
                self.conn, run_id, actor_id=1, actor_role="owner", now=3
            )
            self.assertTrue(changed)
        self.assertEqual(
            self.conn.execute(
                "SELECT status FROM collaboration_runs WHERE id=?", (run_id,)
            ).fetchone()[0],
            "cancelled",
        )
        statuses = {
            row[0] for row in self.conn.execute(
                "SELECT status FROM tasks WHERE id IN (%s)" %
                ",".join("?" for _ in task_ids),
                tuple(task_ids.values()),
            )
        }
        self.assertEqual(statuses, {"cancelled"})
        self.assertEqual(
            self.conn.execute(
                "SELECT COUNT(*) FROM collaboration_task_mutations"
            ).fetchone()[0],
            0,
        )

    def test_expiry_and_source_revision_cancel_held_tasks(self):
        with write_transaction(self.conn):
            expired_run, expired_tasks = self.create(deadline=5)
        with write_transaction(self.conn):
            self.assertEqual(expire_store_due(self.conn, now=5), 1)
        self.assertEqual(
            self.conn.execute(
                "SELECT status FROM collaboration_runs WHERE id=?", (expired_run,)
            ).fetchone()[0],
            "expired",
        )
        self.assertTrue(all(
            row[0] == "cancelled" for row in self.conn.execute(
                "SELECT status FROM tasks WHERE id IN (%s)" %
                ",".join("?" for _ in expired_tasks),
                tuple(expired_tasks.values()),
            )
        ))

        with write_transaction(self.conn):
            edited_run, edited_tasks = self.create(
                source_message_id=21, deadline=100, now=6
            )
            self.conn.execute(
                "UPDATE messages SET edited_at=7 WHERE id=21"
            )
        with write_transaction(self.conn):
            self.assertEqual(expire_due_with_tasks(self.conn, now=8), 1)
        self.assertEqual(
            self.conn.execute(
                "SELECT status FROM collaboration_runs WHERE id=?", (edited_run,)
            ).fetchone()[0],
            "cancelled",
        )
        self.assertTrue(all(
            row[0] == "cancelled" for row in self.conn.execute(
                "SELECT status FROM tasks WHERE id IN (%s)" %
                ",".join("?" for _ in edited_tasks),
                tuple(edited_tasks.values()),
            )
        ))

    def test_failed_binding_rolls_back_run_tasks_messages_and_audit(self):
        with self.assertRaisesRegex(RuntimeError, "forced rollback"):
            with write_transaction(self.conn):
                self.create()
                raise RuntimeError("forced rollback")
        self.assertEqual(
            self.conn.execute("SELECT COUNT(*) FROM collaboration_runs").fetchone()[0],
            0,
        )
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM tasks").fetchone()[0], 0)
        self.assertEqual(
            self.conn.execute(
                "SELECT COUNT(*) FROM messages WHERE kind='task_card'"
            ).fetchone()[0],
            0,
        )
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM audit").fetchone()[0], 0)


if __name__ == "__main__":
    unittest.main()
