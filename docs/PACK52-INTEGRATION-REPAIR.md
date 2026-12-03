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

## WP2 canonical signed metadata transport (next slice)

Reused the canonical ledger/adapter and signed MCP protocol from maintenance commit `2a638d370f47a1b37c76a3e311a9d315f15e39d9`, rather than porting the historical open-task claim system. The schema additions are separate tables for opaque execution bindings, dispatch approvals, public keys and nonce receipts. The legacy v1 rehearsal remains isolated. Existing blocked task guards and the integration branch's member-removal and attachment tests remain intact. The opt-in transport is registered only on the canonical schema when `PACK_COLLABORATION_EXECUTOR_TRANSPORT=1`; no installer or service enables it, and it never sends a Provider request. The existing canonical MCP regression additionally checks default-off registration, signed bind/claim/start/finish, invalid identity/signature/replay and revocation. The App coordinator, journal, budget and local context integration remain future WP2 work. Do not enable live execution or merge on the strength of metadata-only tests.

## WP2 local execution foundation

Port the existing maintenance baseline's execution journal, immutable result store, integer USD budget ledger and pricing, separate Ark CNY reference quote, workspace process lease and device signer together with their existing tests. These are the exact source files from `2a638d370f47a1b37c76a3e311a9d315f15e39d9`; no new dependencies, migrations of real user data, or default-enabled collaboration paths are introduced by this slice. They provide the prerequisites for the canonical Provider client and collaboration coordinator port. Until the App actually shares these services with a canonical coordinator, the legacy host remains fail-closed and this foundation does not constitute live execution integration. The two existing local account directories remain distinct; no implicit profile, key or context migration is authorized.

## WP2 canonical client and coordinator port

Reuse the maintenance baseline's Provider client, streaming parser, approved request archive, collaboration bindings, coordinator, workspace review and local dispatcher, together with the full canonical regression tests. The settings test dialog now uses a single process-wide workspace lease, execution journal and cost ledger; each explicitly new test invocation gets its own execution ID. The canonical workspace factory reuses those services and creates no pairing or network traffic merely by opening it. Existing legacy enrollment, historical host and separate accounts directory remain unchanged and cannot be used as a substitute for the new authorization path. The owner review UI and exact signed Hub transport still need integration. Volcengine remains unpriced for real dispatch; the CNY quote is a separate reference, not a USD spending grant. No actual API invocation or real user-data migration is part of this port.

## WP2 experimental App review and signed transport

The canonical local collaboration sheet from maintenance commit `2a638d370f47a1b37c76a3e311a9d315f15e39d9` is available separately from the historical #52 workbench. It shares the existing settings workspace's registry, journal, budget ledger and bindings; no implicit account migration occurs. The App requires explicit `PACK_EXPERIMENTAL_COLLABORATION_UI=1` and the Hub requires `PACK_COLLABORATION_EXECUTOR_TRANSPORT=1`. Neither is set by installation or normal startup. The default sheet can read local records but cannot mutate the Hub or invoke Providers. Captured room/connection identity is checked before reserve, review, pairing, commands and cancellation; scope change/disappearance requests local cancellation. The signed calls use a fresh owner-authenticated MCP session, an explicit tool allowlist, a bounded response check, matching RPC ID and sanitized failure, without automatic retries. Requests and authorized dependency outputs go only to selected Providers; the Hub receives metadata and results stay local. Actual GUI/Keychain/Provider validation and explicit result publication from this sheet are still pending. No real calls were made. The legacy workspace and adapters are retained for migration review and do not become the canonical path.

## WP2 final result publication

The canonical sheet can review and explicitly publish only a verified local answer/synthesis result of a successful owner-scoped run. It compares the fresh Hub snapshot with the exact persisted plan, requires the approved profile/provider and completed journal result, and never automatically includes other steps, original requests, or credentials. Confirmation re-reads the remote plan and revalidates the immutable text before a one-shot publication marker is written to the private binding store. A crash, scope change or ambiguous reply after the marker cannot permit automatic replay; manual inspection of the original room is required. Existing snapshots decode the optional marker as absent. No production switch is enabled or real publication performed by this change. A lost receipt is not automatically reconciled; the marker is deliberately retained.
