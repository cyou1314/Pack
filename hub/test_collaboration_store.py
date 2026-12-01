import os
import sqlite3
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor

from collaboration_store import (
    cancel_run,
    claim_step,
    create_run,
    enable_run,
    expire_due,
    finish_step,
    initialize,
    snapshot,
    write_transaction,
)


class CollaborationStoreTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = os.path.join(self.tmp.name, "hub.db")
        self.conn = self.connect()
        self.addCleanup(self.conn.close)
        self.seed_base_schema(self.conn)
        initialize(self.conn)
        self.eligible = {2, 3, 4, 5}

    def connect(self):
        conn = sqlite3.connect(self.path, timeout=10)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA foreign_keys=ON")
        conn.execute("PRAGMA busy_timeout=10000")
        return conn

    @staticmethod
    def seed_base_schema(conn):
        conn.executescript("""
            CREATE TABLE members(
                id INTEGER PRIMARY KEY, name TEXT UNIQUE NOT NULL,
                role TEXT NOT NULL, removed_at REAL,
                kind TEXT, bound_room_id INTEGER, access_mode TEXT);
            CREATE TABLE rooms(id INTEGER PRIMARY KEY, archived_at REAL);
            CREATE TABLE messages(
                id INTEGER PRIMARY KEY, room_id INTEGER NOT NULL,
                author_id INTEGER NOT NULL, kind TEXT NOT NULL, deleted_at REAL,
                edited_at REAL);
            CREATE TABLE hub_settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO members VALUES
                (1,'owner','member',NULL,NULL,NULL,NULL),
                (2,'agent-a','member',NULL,NULL,NULL,NULL),
                (3,'agent-b','member',NULL,NULL,NULL,NULL),
                (4,'agent-c','member',NULL,NULL,NULL,NULL),
                (5,'agent-d','member',NULL,NULL,NULL,NULL);
            INSERT INTO rooms VALUES(10,NULL);
            INSERT INTO hub_settings VALUES('external_enabled','1');
            INSERT INTO messages VALUES(20,10,1,'chat',NULL,NULL);
            INSERT INTO messages VALUES(21,10,1,'chat',NULL,NULL);
            INSERT INTO messages VALUES(22,10,1,'chat',NULL,NULL);
            INSERT INTO messages VALUES(23,10,1,'chat',NULL,NULL);
            INSERT INTO messages VALUES(24,10,1,'chat',NULL,NULL);
        """)

    def create(self, enabled=False, **overrides):
        args = dict(
            room_id=10,
            source_message_id=20,
            owner_id=1,
            now=1,
            deadline=100,
            actor_role="owner",
            mode="team",
            eligible_member_ids=self.eligible,
            leader_id=2,
            worker_ids=(3, 4),
            reviewer_id=5,
            max_calls=4,
        )
        args.update(overrides)
        run_id = create_run(self.conn, **args)
        if enabled:
            enable_run(
                self.conn, run_id, actor_id=1, actor_role="owner", now=args["now"])
        return run_id

    def test_idempotency_and_conflicts(self):
        with write_transaction(self.conn):
            run_id = self.create()
            self.assertEqual(run_id, self.create())
            with self.assertRaises(ValueError):
                self.create(deadline=101)
            with self.assertRaises(ValueError):
                self.create(actor_role="member")
            self.assertNotEqual(run_id, self.create(source_message_id=21))
        initialize(self.conn)
        with write_transaction(self.conn):
            self.assertEqual(run_id, self.create(now=200))
        self.assertEqual(snapshot(self.conn, run_id)["calls_used"], 0)

    def test_existing_run_schema_migrates_to_disabled_execution(self):
        with write_transaction(self.conn):
            run_id = self.create()
        self.conn.execute("ALTER TABLE collaboration_runs DROP COLUMN execution_enabled")
        self.conn.commit()

        initialize(self.conn)
        state = snapshot(self.conn, run_id)
        self.assertFalse(state["execution_enabled"])
        self.assertEqual(state["status"], "active")

    def test_run_is_disabled_until_owner_enables_it(self):
        with write_transaction(self.conn):
            run_id = self.create()
            self.assertFalse(snapshot(self.conn, run_id)["execution_enabled"])
            self.assertIsNone(claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=2))
            with self.assertRaises(PermissionError):
                enable_run(
                    self.conn, run_id, actor_id=2, actor_role="owner", now=2)
            self.assertTrue(enable_run(
                self.conn, run_id, actor_id=1, actor_role="owner", now=2))
            self.assertFalse(enable_run(
                self.conn, run_id, actor_id=1, actor_role="owner", now=3))
            self.assertTrue(snapshot(self.conn, run_id)["execution_enabled"])
            self.assertTrue(claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=4))

    def test_step_claim_id_is_idempotent_without_spending_budget_twice(self):
        with write_transaction(self.conn):
            run_id = self.create(enabled=True)
            claim_id = "a" * 32
            first = claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=2, claim_id=claim_id)
            replay = claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=3, claim_id=claim_id)
            different = claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=3, claim_id="b" * 32)
            wrong_member = claim_step(
                self.conn, run_id, "work-0", member_id=4,
                eligible_member_ids=self.eligible, now=3, claim_id=claim_id)
            self.assertEqual(first, claim_id)
            self.assertEqual(replay, first)
            self.assertIsNone(different)
            self.assertIsNone(wrong_member)
            self.assertEqual(snapshot(self.conn, run_id)["calls_used"], 1)

    def test_dependencies_budget_and_success(self):
        with write_transaction(self.conn):
            run_id = self.create(enabled=True)
            self.assertIsNone(claim_step(
                self.conn, run_id, "review", member_id=5,
                eligible_member_ids=self.eligible, now=2))
            self.assertIsNone(claim_step(
                self.conn, run_id, "work-0", member_id=4,
                eligible_member_ids=self.eligible, now=2))
            first = claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=2)
            second = claim_step(
                self.conn, run_id, "work-1", member_id=4,
                eligible_member_ids=self.eligible, now=2)
            self.assertTrue(first and second)
            self.assertIsNone(claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=2))
            self.assertFalse(finish_step(
                self.conn, run_id, "work-0", member_id=3, fence="00000000000000000000000000000000",
                succeeded=True, now=3))
            self.assertFalse(finish_step(
                self.conn, run_id, "work-0", member_id=4, fence=first,
                succeeded=True, now=3))
            self.assertTrue(finish_step(
                self.conn, run_id, "work-0", member_id=3, fence=first,
                succeeded=True, now=3))
            self.assertFalse(finish_step(
                self.conn, run_id, "work-0", member_id=3, fence=first,
                succeeded=True, now=3))
            self.assertIsNone(claim_step(
                self.conn, run_id, "review", member_id=5,
                eligible_member_ids=self.eligible, now=3))
            self.assertTrue(finish_step(
                self.conn, run_id, "work-1", member_id=4, fence=second,
                succeeded=True, now=3))
            review = claim_step(
                self.conn, run_id, "review", member_id=5,
                eligible_member_ids=self.eligible, now=4)
            self.assertTrue(review)
            self.assertIsNone(claim_step(
                self.conn, run_id, "final", member_id=2,
                eligible_member_ids=self.eligible, now=4))
            self.assertTrue(finish_step(
                self.conn, run_id, "review", member_id=5, fence=review,
                succeeded=True, now=5))
            final = claim_step(
                self.conn, run_id, "final", member_id=2,
                eligible_member_ids=self.eligible, now=6)
            self.assertTrue(final)
            self.assertTrue(finish_step(
                self.conn, run_id, "final", member_id=2, fence=final,
                succeeded=True, now=7))
            self.assertFalse(cancel_run(
                self.conn, run_id, actor_id=1, actor_role="owner", now=8))
        state = snapshot(self.conn, run_id)
        self.assertEqual((state["status"], state["calls_used"]), ("succeeded", 4))
        self.assertFalse(state["execution_enabled"])
        self.assertTrue(all(step["status"] == "succeeded" for step in state["steps"]))
        self.assertEqual(
            next(step for step in state["steps"] if step["key"] == "final")["after"],
            ["review", "work-0", "work-1"],
        )

    def test_failure_stops_other_inflight_steps(self):
        with write_transaction(self.conn):
            run_id = self.create(enabled=True)
            first = claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=2)
            second = claim_step(
                self.conn, run_id, "work-1", member_id=4,
                eligible_member_ids=self.eligible, now=2)
            self.assertTrue(finish_step(
                self.conn, run_id, "work-0", member_id=3, fence=first,
                succeeded=False, now=3))
            self.assertFalse(finish_step(
                self.conn, run_id, "work-1", member_id=4, fence=second,
                succeeded=True, now=3))
            self.assertIsNone(claim_step(
                self.conn, run_id, "review", member_id=5,
                eligible_member_ids=self.eligible, now=4))
        state = snapshot(self.conn, run_id)
        self.assertEqual(state["status"], "failed")
        self.assertFalse(state["execution_enabled"])
        self.assertEqual(state["calls_used"], 2)
        self.assertEqual(
            {step["status"] for step in state["steps"]},
            {"failed", "cancelled"},
        )

    def test_owner_only_cancel_and_expiry(self):
        with write_transaction(self.conn):
            run_id = self.create(enabled=True)
            with self.assertRaises(ValueError):
                cancel_run(self.conn, run_id, actor_id=1, actor_role="member", now=2)
            with self.assertRaises(PermissionError):
                cancel_run(self.conn, run_id, actor_id=2, actor_role="owner", now=2)
            self.assertTrue(cancel_run(
                self.conn, run_id, actor_id=1, actor_role="owner", now=2))
            self.assertFalse(cancel_run(
                self.conn, run_id, actor_id=1, actor_role="owner", now=3))
            second = self.create(source_message_id=21)
            third = self.create(source_message_id=22)
            archived = self.create(source_message_id=23)
            archived_swept = self.create(source_message_id=24)
            self.conn.execute("UPDATE rooms SET archived_at=10 WHERE id=10")
            self.assertIsNone(claim_step(
                self.conn, archived, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=11))
            self.assertEqual(snapshot(self.conn, archived)["status"], "cancelled")
            self.assertEqual(expire_due(self.conn, now=50), 3)
            self.assertEqual(snapshot(self.conn, archived_swept)["status"], "cancelled")
            self.assertEqual(expire_due(self.conn, now=100), 0)
        self.assertEqual(snapshot(self.conn, run_id)["status"], "cancelled")
        self.assertFalse(snapshot(self.conn, run_id)["execution_enabled"])
        self.assertEqual(snapshot(self.conn, second)["status"], "cancelled")
        self.assertEqual(snapshot(self.conn, third)["status"], "cancelled")

    def test_member_revocation_and_external_room_binding_fail_closed(self):
        with write_transaction(self.conn):
            run_id = self.create(enabled=True, source_message_id=21)
            self.conn.execute("UPDATE members SET removed_at=10 WHERE id=3")
            self.assertIsNone(claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=11))
            self.conn.execute(
                "INSERT INTO members(id,name,role,removed_at,kind,bound_room_id,access_mode) "
                "VALUES(6,'external-a','member',NULL,'external',10,'full')")
            self.conn.execute(
                "UPDATE hub_settings SET value='0' WHERE key='external_enabled'")
            with self.assertRaises(ValueError):
                self.create(
                    source_message_id=22, mode="focus", worker_ids=(),
                    reviewer_id=None, leader_id=6,
                    eligible_member_ids=self.eligible | {6}, max_calls=1)
            self.conn.execute(
                "UPDATE hub_settings SET value='1' WHERE key='external_enabled'")
            self.conn.execute(
                "INSERT INTO members(id,name,role,removed_at,kind,bound_room_id,access_mode) "
                "VALUES(7,'external-b','member',NULL,'external',999,'full')")
            with self.assertRaises(ValueError):
                self.create(
                    source_message_id=23, mode="focus", worker_ids=(),
                    reviewer_id=None, leader_id=7,
                    eligible_member_ids=self.eligible | {7}, max_calls=1)
            self.conn.execute(
                "INSERT INTO members(id,name,role,removed_at,kind,bound_room_id,access_mode) "
                "VALUES(8,'readonly-agent','member',NULL,NULL,NULL,'readonly')")
            with self.assertRaises(ValueError):
                self.create(
                    source_message_id=24, mode="focus", worker_ids=(),
                    reviewer_id=None, leader_id=8,
                    eligible_member_ids=self.eligible | {8}, max_calls=1)

    def test_source_message_provenance_is_required(self):
        with write_transaction(self.conn):
            self.conn.execute(
                "INSERT INTO messages VALUES(30,10,2,'chat',NULL,NULL)")
            with self.assertRaises(ValueError):
                self.create(source_message_id=30)
            self.conn.execute(
                "INSERT INTO messages VALUES(31,10,1,'chat',123,NULL)")
            with self.assertRaises(ValueError):
                self.create(source_message_id=31)
            self.conn.execute("INSERT INTO rooms VALUES(11,123)")
            self.conn.execute("INSERT INTO messages VALUES(32,11,1,'chat',NULL,NULL)")
            with self.assertRaises(ValueError):
                self.create(room_id=11, source_message_id=32)

    def test_source_message_edit_cancels_run(self):
        with write_transaction(self.conn):
            run_id = self.create(enabled=True, source_message_id=24)
            self.conn.execute(
                "UPDATE messages SET edited_at=11 WHERE id=24")
            self.assertIsNone(claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=12))
            self.assertEqual(snapshot(self.conn, run_id)["status"], "cancelled")

    def test_transaction_rollback_and_restart_persistence(self):
        with self.assertRaises(RuntimeError):
            self.create()
        with self.assertRaises(ValueError):
            with write_transaction(self.conn):
                run_id = self.create(enabled=True)
                claim_step(
                    self.conn, run_id, "work-0", member_id=3,
                    eligible_member_ids=self.eligible, now=2)
                raise ValueError("injected rollback")
        self.assertIsNone(snapshot(self.conn, run_id))
        with write_transaction(self.conn):
            run_id = self.create(enabled=True)
            self.assertTrue(claim_step(
                self.conn, run_id, "work-0", member_id=3,
                eligible_member_ids=self.eligible, now=2))
        reopened = self.connect()
        try:
            with write_transaction(reopened):
                self.assertIsNone(claim_step(
                    reopened, run_id, "work-0", member_id=3,
                    eligible_member_ids=self.eligible, now=3))
            self.assertEqual(snapshot(reopened, run_id)["calls_used"], 1)
        finally:
            reopened.close()

    def test_concurrent_claims_reserve_only_once(self):
        with write_transaction(self.conn):
            run_id = self.create(enabled=True)

        def worker():
            conn = self.connect()
            try:
                with write_transaction(conn):
                    return claim_step(
                        conn, run_id, "work-0", member_id=3,
                        eligible_member_ids=self.eligible, now=2)
            finally:
                conn.close()

        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda _: worker(), range(2)))
        self.assertEqual(sum(result is not None for result in results), 1)
        self.assertEqual(snapshot(self.conn, run_id)["calls_used"], 1)

    def test_foreign_keys_and_metadata_only_schema(self):
        foreign_keys = self.conn.execute("PRAGMA foreign_keys").fetchone()[0]
        self.assertEqual(foreign_keys, 1)
        columns = {
            table: {row[1] for row in self.conn.execute(f"PRAGMA table_info({table})")}
            for table in (
                "collaboration_runs", "collaboration_steps",
                "collaboration_dependencies",
            )
        }
        for forbidden in ("body", "prompt", "context", "result", "secret", "output"):
            self.assertTrue(
                all(forbidden not in names for names in columns.values()),
                (forbidden, columns),
            )
        self.assertIsNone(self.conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' "
            "AND name='collaboration_requests'").fetchone())
        self.assertEqual(self.conn.execute("PRAGMA foreign_key_check").fetchall(), [])

    def test_initialize_requires_foreign_keys(self):
        conn = sqlite3.connect(":memory:")
        try:
            with self.assertRaises(RuntimeError):
                initialize(conn)
        finally:
            conn.close()


if __name__ == "__main__":
    unittest.main()
