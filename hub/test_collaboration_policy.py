import unittest

from collaboration_policy import (
    ROLE_OUTPUT_LIMITS,
    plan_collaboration,
    role_for_step,
    suggest_roles,
)


class CollaborationPolicyTests(unittest.TestCase):
    def plan(self, **overrides):
        args = dict(
            actor_role="owner",
            mode="focus",
            eligible={"a", "b", "c", "d", "e"},
            leader="a",
        )
        args.update(overrides)
        return plan_collaboration(**args)

    def test_focus_never_broadcasts(self):
        steps = self.plan()
        self.assertEqual([(step.member, step.after) for step in steps], [("a", ())])

    def test_compare_parallel_then_synthesis(self):
        steps = self.plan(mode="compare", workers=("b", "c"))
        self.assertEqual(len(steps), 4)
        self.assertTrue(all(not step.after for step in steps[:-1]))
        self.assertEqual(steps[-1].member, "a")
        self.assertEqual(steps[-1].after, tuple(step.key for step in steps[:-1]))

    def test_team_requires_review_before_final(self):
        steps = self.plan(mode="team", workers=("b", "c"), reviewer="d")
        self.assertEqual([step.member for step in steps], ["b", "c", "d", "a"])
        self.assertEqual(steps[2].after, ("work-0", "work-1"))
        self.assertEqual(steps[3].after, ("work-0", "work-1", "review"))

    def test_fail_closed(self):
        for overrides in (
            dict(actor_role="member"),
            dict(actor_role="dispatcher"),
            dict(leader="outside"),
            dict(mode="compare", workers=("outside",)),
            dict(mode="compare", workers=("a",)),
            dict(mode="compare", workers=("b", "b")),
            dict(mode="focus", workers=("b",)),
            dict(mode="team", workers=("b",)),
            dict(mode="team", workers=("b",), reviewer="b"),
            dict(mode="team", workers=("b",), reviewer="outside"),
            dict(mode="compare", workers=("b",), max_calls=2),
            dict(max_calls=0),
            dict(max_calls=9),
            dict(max_calls=True),
            dict(mode="free"),
            dict(eligible=["a", "b"]),
            dict(eligible={"a", 2}),
        ):
            with self.subTest(overrides=overrides):
                with self.assertRaises(ValueError):
                    self.plan(**overrides)

    def test_max_team_budget(self):
        self.assertEqual(
            len(self.plan(mode="team", workers=("b", "c", "d"),
                          reviewer="e", max_calls=5)),
            5,
        )
        with self.assertRaises(ValueError):
            self.plan(mode="team", workers=("b", "c", "d"),
                      reviewer="e", max_calls=4)

    def test_step_roles_and_output_limits_are_bounded(self):
        self.assertEqual(role_for_step("answer"), "answer")
        self.assertEqual(role_for_step("analysis-2"), "independent-analysis")
        self.assertEqual(role_for_step("work-1"), "worker")
        self.assertEqual(role_for_step("review"), "review")
        self.assertEqual(role_for_step("final"), "synthesis")
        self.assertEqual(ROLE_OUTPUT_LIMITS["review"], 2048)
        with self.assertRaises(ValueError):
            role_for_step("arbitrary")


class RouteEfficiencyTests(unittest.TestCase):
    def candidate(self, member_id, provider, pct=20, **changes):
        row = dict(
            member_id=member_id,
            provider=provider,
            account_ref=f"ref-{member_id}",
            online=True,
            queue=0,
            active_plan=False,
            execution_allowed=True,
            quota_state="available",
            quota_pct=pct,
        )
        row.update(changes)
        return row

    def test_compare_prefers_distinct_ecosystems_at_same_readiness(self):
        rows = [
            self.candidate(1, "chatgpt", 1),
            self.candidate(2, "openai", 2),
            self.candidate(3, "gemini-api", 30),
            self.candidate(4, "doubao", 40),
        ]
        route = suggest_roles(mode="compare", candidates=rows, worker_count=2)
        self.assertEqual(
            route,
            dict(leader=1, workers=[3, 4], reviewer=None, planned_calls=4),
        )
        self.assertEqual(
            route,
            suggest_roles(mode="compare", candidates=list(reversed(rows)), worker_count=2),
        )

    def test_known_quota_precedes_diversity_and_focus_unchanged(self):
        rows = [
            self.candidate(1, "openai", 1),
            self.candidate(2, "chatgpt", 2),
            self.candidate(3, "gemini", None, quota_state="unknown"),
        ]
        self.assertEqual(suggest_roles(mode="focus", candidates=rows)["leader"], 1)
        self.assertEqual(
            suggest_roles(mode="compare", candidates=rows, allow_unknown_quota=True)["workers"],
            [2],
        )

    def test_disabled_busy_and_duplicate_refs_never_fill_roles(self):
        rows = [
            self.candidate(1, "openai", 1, account_ref="REF"),
            self.candidate(2, "gemini", 2, account_ref="ref"),
            self.candidate(3, "doubao", 0, execution_allowed=False),
            self.candidate(4, "gemini-api", 0, queue=1),
        ]
        self.assertIsNone(suggest_roles(mode="compare", candidates=rows))
        rows.append(self.candidate(5, "volcengine", 50))
        self.assertEqual(
            suggest_roles(mode="compare", candidates=rows)["workers"],
            [5],
        )

    def test_unknown_quota_requires_explicit_opt_in(self):
        unknown = self.candidate(1, "openai", None, quota_state="unknown")
        self.assertIsNone(suggest_roles(mode="focus", candidates=[unknown]))
        self.assertEqual(
            suggest_roles(mode="focus", candidates=[unknown], allow_unknown_quota=True),
            dict(leader=1, workers=[], reviewer=None, planned_calls=1),
        )

    def test_malformed_or_untrusted_candidates_are_excluded(self):
        invalid_member = self.candidate(8, "volcengine", 20)
        invalid_member["member_id"] = True
        rows = [
            self.candidate(1, "openai", 20, execution_allowed=False),
            self.candidate(2, "gemini", 20, online="yes"),
            self.candidate(3, "doubao", 101),
            self.candidate(4, "volcengine", float("nan")),
            self.candidate(5, "openai", 20, account_ref=" "),
            self.candidate(6, "gemini", 20, active_plan=True),
            self.candidate(7, "doubao", 20, queue=True),
            invalid_member,
            {"member_id": 9, "provider": "openai"},
        ]
        self.assertIsNone(suggest_roles(mode="focus", candidates=rows))

    def test_known_quota_duplicate_wins_before_reference_deduplication(self):
        rows = [
            self.candidate(1, "openai", None, account_ref="shared-ref", quota_state="unknown"),
            self.candidate(2, "gemini", 10, account_ref="SHARED-REF"),
        ]
        self.assertEqual(
            suggest_roles(mode="focus", candidates=rows),
            dict(leader=2, workers=[], reviewer=None, planned_calls=1),
        )
        self.assertEqual(
            suggest_roles(mode="focus", candidates=rows, allow_unknown_quota=True),
            dict(leader=2, workers=[], reviewer=None, planned_calls=1),
        )

    def test_duplicate_member_cannot_fill_multiple_roles(self):
        rows = [
            self.candidate(1, "openai", 5, account_ref="account-a"),
            self.candidate(1, "gemini", 1, account_ref="account-b"),
            self.candidate(2, "doubao", 20, account_ref="account-c"),
        ]
        # Two profiles for one member do not count as two independent agents.
        self.assertIsNone(suggest_roles(mode="compare", candidates=rows[:2]))
        self.assertEqual(
            suggest_roles(mode="compare", candidates=rows, worker_count=1),
            dict(leader=1, workers=[2], reviewer=None, planned_calls=3),
        )

    def test_invalid_routing_options_fail_closed(self):
        for kwargs in (
            dict(worker_count=True),
            dict(worker_count=0),
            dict(max_calls=True),
            dict(max_calls=0),
            dict(allow_unknown_quota=1),
        ):
            with self.subTest(kwargs=kwargs):
                with self.assertRaises(ValueError):
                    suggest_roles(mode="compare", candidates=[], **kwargs)

    def test_non_iterable_candidates_return_no_route(self):
        self.assertIsNone(suggest_roles(mode="focus", candidates=None))


if __name__ == "__main__":
    unittest.main()
