# PR #76: schema integration repair status

PR #76 is an adoption branch, not the maintenance baseline. At 289e009 the
Hub unit suite failed in five legacy dispatch setup calls and the installer
manifest regression failed because its independent expected set omitted
collaboration_task_adapter.py. Runtime and browser jobs passed.

The installer regression now uses the canonical owner/source/integer-member
ledger contract and requires exact manifest parity. A subsequent syntax error
in the nested fixture was corrected in 9b27330.

The canonical live Hub must never route its blocked reservation links through
the older #52 open-task bridge merely because the link table exists. The
canonical expiry path, member removal, direct claim denial and owner-only
run cancellation boundary are preserved; legacy context MCP registration is
not enabled on the canonical schema.

Remaining WP2 is a real schema/authorization port, not just renaming keyword
arguments. Old #52 tests still exercise the original open-task contract. Its
store used text member keys and link member_id, while main uses integer
member_id, source/owner provenance and held links with created_at. In
particular, the canonical store rejects ordinary claim_step/finish_step for
linked tasks. The old context/guard/migration and managed-run callers need
reconciliation, including private request/result ownership, before adopting
live execution. Do not restore the old store, delete/skip failing tests or
relax the canonical triggers to turn CI green. Keep this PR Draft until that
work and full CI are complete. The original #52 branch remains intact.

## Contract isolation repair

The frozen #52 store is kept in `collaboration_legacy_v1.py`; the existing legacy dispatch, guard, context, migration, registry and actual MCP integration tests retain their assertions and exercise the versioned v1 contract explicitly. The normal Hub refuses the v1 or mixed schema and the legacy apply CLI is disabled. Canonical regression coverage still exercises the current owner-bound blocked ledger. This is a safe staging separation, **not** completion of the future live WP2 port. The latter must reconcile exact execution identity, context privacy, budget and task fencing with the canonical journal and blocked-link schema before any production enablement. No migration of an actual Hub was attempted.

The Swift merge also brought in a second `AgentHTTPTransport`/`AgentURLSessionTransport` pair. The historical collaboration wire protocol and concrete transport now use distinct `AgentCollaboration*` names. The legacy adapter and host require an explicit injected transport; the default host rejects execution before claiming or loading credentials, and the canonical `AgentProviderClient` remains unchanged. Legacy mock tests still exercise real request construction/authorization/response parsing. This is not authorization to use the legacy path for paid execution.
