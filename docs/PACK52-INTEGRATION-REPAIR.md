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
