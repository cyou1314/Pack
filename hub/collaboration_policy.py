"""Pure, bounded collaboration planning and deterministic role suggestion.

This module is deliberately not imported by the live Hub. Planning is not
authorization, persistence, task dispatch, Provider execution, or permission to
share private context. The trusted Hub adapter must authenticate the owner,
resolve room-scoped identities and readiness, and enforce budgets atomically.
"""
from dataclasses import dataclass
import math


@dataclass(frozen=True)
class Step:
    key: str
    member: str
    role: str
    after: tuple[str, ...] = ()


def plan_collaboration(*, actor_role: str, mode: str, eligible: set[str],
                       leader: str, workers: tuple[str, ...] = (),
                       reviewer: str | None = None, max_calls: int = 5) -> tuple[Step, ...]:
    """Return a bounded DAG or reject the whole plan; never silently broadcast."""
    if actor_role != "owner":
        raise ValueError("owner authorization required")
    if (not isinstance(eligible, (set, frozenset))
            or any(not isinstance(member, str) or not member for member in eligible)):
        raise ValueError("invalid eligible member set")
    if type(max_calls) is not int or not 1 <= max_calls <= 8:
        raise ValueError("call budget must be 1..8")
    if mode not in ("focus", "compare", "team"):
        raise ValueError("unsupported collaboration mode")
    if not isinstance(workers, tuple) or len(workers) > 3:
        raise ValueError("invalid workers")

    selected = (leader,) + workers + (() if reviewer is None else (reviewer,))
    if any(not isinstance(member, str) or not member or member not in eligible
           for member in selected):
        raise ValueError("member not eligible")
    if len(set(selected)) != len(selected):
        raise ValueError("roles must be distinct")

    if mode == "focus":
        if workers or reviewer is not None:
            raise ValueError("focus requires only one member")
        steps = (Step("answer", leader, "answer"),)
    elif mode == "compare":
        if not 1 <= len(workers) <= 2 or reviewer is not None:
            raise ValueError("compare requires one or two peers, no reviewer")
        parallel = tuple(
            Step(f"analysis-{index}", member, "independent-analysis")
            for index, member in enumerate((leader,) + workers)
        )
        steps = parallel + (
            Step("final", leader, "synthesis", tuple(step.key for step in parallel)),
        )
    else:
        if not workers or reviewer is None:
            raise ValueError("team requires workers and an independent reviewer")
        parallel = tuple(
            Step(f"work-{index}", member, "worker")
            for index, member in enumerate(workers)
        )
        review = Step("review", reviewer, "review", tuple(step.key for step in parallel))
        steps = parallel + (
            review,
            Step("final", leader, "synthesis",
                 tuple(step.key for step in parallel) + (review.key,)),
        )

    if len(steps) > max_calls:
        raise ValueError("call budget exceeded")
    return steps


ROLE_OUTPUT_LIMITS = {
    "answer": 4096,
    "independent-analysis": 2048,
    "worker": 3072,
    "review": 2048,
    "synthesis": 4096,
}


def role_for_step(key: str) -> str:
    if key == "answer":
        return "answer"
    if key == "final":
        return "synthesis"
    if key == "review":
        return "review"
    if key in ("analysis-0", "analysis-1", "analysis-2"):
        return "independent-analysis"
    if key in ("work-0", "work-1", "work-2"):
        return "worker"
    raise ValueError("invalid collaboration step")


_PROVIDER_FAMILIES = {
    "chatgpt": "openai",
    "openai": "openai",
    "gemini": "gemini",
    "gemini-api": "gemini",
    "doubao": "bytedance",
    "volcengine": "bytedance",
}


def _candidate(candidate):
    """Return a normalized safe candidate, or None for malformed/unready input."""
    if not isinstance(candidate, dict):
        return None

    member_id = candidate.get("member_id")
    provider = candidate.get("provider")
    account_ref = candidate.get("account_ref")
    online = candidate.get("online")
    queue = candidate.get("queue")
    active_plan = candidate.get("active_plan")
    execution_allowed = candidate.get("execution_allowed")
    quota_state = candidate.get("quota_state")
    quota_pct = candidate.get("quota_pct")

    if type(member_id) is not int or member_id <= 0:
        return None
    if not isinstance(provider, str) or not provider.strip():
        return None
    if not isinstance(account_ref, str) or not account_ref.strip():
        return None
    if type(online) is not bool or not online:
        return None
    if type(queue) is not int or queue < 0 or queue != 0:
        return None
    if type(active_plan) is not bool or active_plan:
        return None
    # Explicit opt-in is required. Missing execution_allowed is not permission.
    if type(execution_allowed) is not bool or not execution_allowed:
        return None
    if quota_state not in ("available", "unknown"):
        return None
    if quota_state == "available":
        if (type(quota_pct) not in (int, float)
                or not math.isfinite(quota_pct)
                or not 0 <= quota_pct <= 100):
            return None

    normalized = dict(candidate)
    normalized["provider"] = provider.strip().casefold()
    normalized["account_ref"] = account_ref.strip()
    normalized["quota_state"] = quota_state
    normalized["quota_pct"] = quota_pct if quota_state == "available" else None
    return normalized


def suggest_roles(*, mode: str, candidates, worker_count: int = 1,
                  max_calls: int = 5, allow_unknown_quota: bool = False):
    """Deterministic owner preview; never creates a run or invokes a model.

    Malformed, busy, disabled, duplicate-member and duplicate-account candidates
    are excluded. Unknown quota is eligible only with an explicit owner choice.
    """
    if (type(worker_count) is not int or type(allow_unknown_quota) is not bool
            or type(max_calls) is not int or not 1 <= max_calls <= 8):
        raise ValueError("invalid routing options")
    if mode == "focus":
        needed, calls = 1, 1
    elif mode == "compare" and 1 <= worker_count <= 2:
        needed, calls = 1 + worker_count, 2 + worker_count
    elif mode == "team" and 1 <= worker_count <= 3:
        needed = calls = 2 + worker_count
    else:
        raise ValueError("invalid routing mode or worker count")
    if calls > max_calls:
        raise ValueError("call budget exceeded")

    try:
        source = list(candidates)
    except TypeError:
        return None

    normalized = [row for row in (_candidate(item) for item in source) if row]
    # Exclude unknown quota before deduplication unless the owner opted in.
    # Then sort by readiness so a lower-ID, unknown-quota duplicate cannot
    # reserve an account reference ahead of a known-available identity.
    eligible = [
        row for row in normalized
        if row["quota_state"] == "available"
        or allow_unknown_quota and row["quota_state"] == "unknown"
    ]
    eligible.sort(key=lambda row: (
        row["quota_state"] != "available",
        row["quota_pct"] if row["quota_state"] == "available" else 101,
        row["member_id"],
        row["account_ref"].casefold(),
        row["provider"],
    ))

    # One room member and one opaque account reference may appear only once.
    # Sorting first makes duplicate resolution independent of input order.
    unique = []
    used_members = set()
    used_refs = set()
    for row in eligible:
        ref = row["account_ref"].casefold()
        if row["member_id"] in used_members or ref in used_refs:
            continue
        used_members.add(row["member_id"])
        used_refs.add(ref)
        unique.append(row)

    def family(row):
        return _PROVIDER_FAMILIES.get(row["provider"], row["provider"])

    selected = []
    used_families = set()
    while len(selected) < needed:
        remaining = [row for row in eligible if row not in selected]
        if not remaining:
            break
        chosen = min(remaining, key=lambda row: (
            row["quota_state"] != "available",
            mode != "focus" and family(row) in used_families,
            row["quota_pct"] if row["quota_state"] == "available" else 101,
            row["member_id"],
            row["account_ref"].casefold(),
        ))
        selected.append(chosen)
        used_families.add(family(chosen))

    if len(selected) != needed:
        return None

    ids = [str(row["member_id"]) for row in selected]
    workers = tuple(ids[1:-1] if mode == "team" else ids[1:])
    reviewer = ids[-1] if mode == "team" else None
    steps = plan_collaboration(
        actor_role="owner",
        mode=mode,
        eligible=set(ids),
        leader=ids[0],
        workers=workers,
        reviewer=reviewer,
        max_calls=max_calls,
    )
    return {
        "leader": int(ids[0]),
        "workers": [int(member) for member in workers],
        "reviewer": int(reviewer) if reviewer else None,
        "planned_calls": len(steps),
    }
