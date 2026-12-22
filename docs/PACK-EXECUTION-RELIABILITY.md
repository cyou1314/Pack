# Pack v2 Execution Reliability and Local-First Orchestration

Implementation status for `feat/local-execution-orchestration`, based on `main` at `0f0d8170e196c015a3567f7d3156ee13c05adc75`.

## Implementation status

- [x] Repository baseline audit and execution reliability specification.
- [x] Local journal integrated into the OpenAI and Gemini API adapter path: stable execution IDs, SHA-256 request fingerprints, durable pre-dispatch state, local response replay, and conservative recovery of ambiguous outcomes.
- [x] Agent Management loads metadata-only unresolved execution records and warns the owner without exposing prompt or response content.
- [x] Versioned OpenAI/Gemini standard text-token pricing, effective-date boundaries, per-profile request/run USD ceilings, persistent local cost reservations, unknown-outcome reservation retention and usage-based settlement.
- [x] Agent Management exposes editable per-request and per-run USD budget limits. New API profiles receive conservative defaults of $0.50 per request and $5.00 per run.
- [x] Serialize invocation ownership in the shared journal actor; persist execution scope, retain uncertain reservations, and prevent a later profile from raising a previously recorded scope ceiling.
- [x] Add a local DAG dispatcher core with bounded parallelism (up to 8, one active invocation per profile within a plan), dependency gating, cycle validation, run deadline, cancellation propagation, and explicit dependency-output grants. It invokes the budgeted API adapter and has no Hub or group publication API.
- [x] Add an internal Hub execution binding and fenced claim/finish adapter for held collaboration steps, with owner checks, immutable execution IDs, dependency and call-budget checks, executor-wide capacity (3) and member exclusion across active runs. Lost claim replies are not reissued; identical completion acknowledgements are idempotent. Public MCP remains execution-disabled.
- [x] Add the Mac-side private collaboration binding store: stable executor/scope/step identities, approved per-run budget, local member-to-profile mapping, explicit dependency grants and persisted claim fence. It does not store prompts or outputs.
- [x] Implement experimental owner + Ed25519 paired-executor metadata transport (bind, claim, revalidate, finish), nonce replay protection, 60-second signature validity, revocation and cancellation of active bound runs. Mac signer stores private keys in the device-only Keychain and HubClient never retries ambiguous signed commands.
- [x] Persist exact local base-request/provider/model approval fingerprints and reject changed approval manifests on binding replay. No prompt or output bodies enter the Hub transport.
- [x] Add the internal local execution coordinator: validate exact approved base requests before any Hub command, acquire single-owner run admission, bind and persist claim fences, revalidate after cost reservation, pin the provider/model, and reconcile completed local journal entries by sending only a metadata completion receipt. Require authoritative succeeded step status before releasing dependencies.
- [x] Add a minimal SwiftUI room collaboration sheet, separate view model and package-scoped workspace facade. The owner selects an existing room message and bound API Agents, reserves a focus/compare/team plan, reviews each base request and budget, explicitly opts into dependency result disclosure, confirms execution, cancels or checks local results. Capability probe and separate owner sessions keep experimental transport gated.
- [x] Acquire an exclusive process-lifetime Agent workspace lease before the production App initializes any registry, journal, ledger or collaboration store. Reject unsafe files and second cooperating instances; do not remove the lock inode on exit. Freeze journal admissions and budget mutations after ambiguous persistence failures until reopening.
- [x] Separate immutable result files and offline completed-result inspection (CI passed at 02c03cd).
- [x] Add logical result capacity admission (512 MiB / 4096 files, reserve one maximum object per dispatch), inventory and read-only uncommitted-result inspection; no automatic deletion or promotion.
- [x] Archive and restore exact owner-approved base requests locally with explicit reconfirmation.
- [ ] Complete explicit retention and authenticated transport crash-injection. Verify the signed app, actual Keychain, real provider requests and end-to-end Mac installation before enabling the experimental transport by default. Existing blocked placeholders remain non-executable via legacy task APIs.
- [ ] Complete provider-aware timeout/cancellation and recovery UI, durable run planning and separate bounded artifact storage.
- [ ] Complete owner-controlled group egress review and crash-injection acceptance.

Pricing is exact-model matched at the standard uncached text-token tier. OpenAI requests explicitly select the standard tier and use explicit-only prompt caching with zero breakpoints. A conservative input upper bound above the OpenAI short-context limit rejects a budgeted request before dispatch. Gemini requests explicitly select the standard tier, and settlement adds thinking tokens to text output. Unexpected billing tiers and incomplete billable usage retain the local cost reservation. Separate pricing for long contexts, cache writes, regional processing and tool charges requires its own validated rates. [OpenAI pricing](https://developers.openai.com/api/docs/pricing) · [OpenAI prompt caching](https://developers.openai.com/api/docs/guides/prompt-caching) · [Gemini usage](https://ai.google.dev/api/interactions) · [Gemini pricing](https://ai.google.dev/gemini-api/docs/pricing)

All four GitHub Actions jobs passed at the handoff HEAD `a6e7500`, including the request archive, result capacity, workspace lease and persistence-failure regressions. Signed macOS acceptance is still outstanding. [GitHub Actions](https://github.com/cyou1314/Pack/actions/runs/46783502270)

The current Agent Management test-chat action creates a fresh execution ID for each explicit send. Callers recovering the same logical invocation must reuse its ID. A new explicit send creates a new invocation and may incur a new charge. The journal and cost ledger rely on the App's exclusive workspace lease. Automatic compaction and retention remain pending.

The local dispatcher is an internal core, not an enabled group-chat feature. The trusted caller must persist the plan, execution IDs and scope before invocation and verify authorization. Dependencies are ordering only; their outputs are never forwarded unless explicitly granted for that step. Cancellation requests local transport cancellation, not guaranteed remote cancellation. Scoped replays of legacy records without a recorded scope fail closed; standalone records remain readable. Scope limits stored on reservations do not substitute for a durable owner-approved run policy; legacy ledger rows may lack the new limit. Parallelism is bounded per plan, not yet across multiple plans or processes.

The Hub's signed metadata transport is experimental and disabled by default. Only an explicit server startup opt-in (`PACK_COLLABORATION_EXECUTOR_TRANSPORT=1`) registers the three executor tools; this is not a recommendation to enable production dispatch yet. The authenticated owner must explicitly pair a device public key. The executor UUID is not a credential; every command additionally requires a fresh Ed25519 signature covering owner ID, executor ID, Unix seconds, nonce and the exact restricted metadata JSON payload. The server rejects replayed nonces and out-of-window signatures. The Mac stores private keys using the existing device-only Keychain backend, with identities scoped to the canonical Hub URL and executor UUID. Revoking a key denies subsequent commands and cancels bound active Hub runs; it cannot guarantee that a previously dispatched external request stopped or avoided billing.

A successful claim must be persisted locally before any provider call. Lost claim replies are not reissued; the held step remains reserved until explicit cancellation/expiry. A fresh signed identical completion can acknowledge a committed receipt after a network failure without repeating the model call. Native task cards remain held and are retired on terminal state; the public run snapshot never returns the fence. The Hub revalidation command checks source revision, current eligibility, run status and fence. The internal coordinator invokes it after cost reservation at the pre-dispatch boundary; it does not eliminate the distributed cancellation race. Local request approval fingerprints bind exact base messages, model and provider plus separate explicit dependency-output grants; historical metadata-only bindings lack approval and must never be dispatched. The fingerprints are not a UI consent event or a complete recovery of the original prompt. The coordinator is explicitly invoked with the exact owner-approved base requests supplied locally. If those originals are unavailable, recovery fails closed. A completed journal record can recover a lost finish acknowledgement without re-entering the Provider client. A denied revalidation releases the local budget reservation and leaves a prepared invocation; an explicit resume must revalidate. The Hub's receipt acceptance is separate from authoritative step success. The minimal app entry point is present, but no automatic group publication or default transport enablement is added. The room sheet probes owner-only capability before reserving tasks. Saved budget, dependency grants and exact base requests can be restored from the binding store and approved request archive. Legacy bindings without an archive require the same requests to be supplied again. The local result list reads from the shared journal. True Mac-device Keychain acceptance is still outstanding.

### Local workspace ownership

The App acquires `AgentWorkspaceLease` before initializing the shared Agent services. The lease uses a private persistent lock inode and nonblocking exclusive OS file locking, with owner, type, permissions and inode checks. A second cooperating App process is refused before journal recovery. Locks release when the owning process exits; never remove the lock file to bypass a conflict. Existing low-level core constructors remain useful for isolated test fixtures and are not independently guarded; the production App must use the shared service boundary. This does not protect against arbitrary external file writers or older App builds that ignore the lock. On journal or cost-ledger persistence errors, the current actor refuses new mutations/admissions until the workspace is reopened; unknown remote outcomes still require reconciliation. No automatic deletion or compaction is introduced.

### Local result storage and offline history

Journal schema v2 stores completed response objects in private immutable `ExecutionResults/<execution-id>.json` files and binds their SHA-256 digests in metadata. Legacy v1 inline results migrate only after the independent files are written and synced; interrupted migrations reuse exact existing objects. No provider request is sent during migration. The App exposes recent 100 completed executions from Agent management independently of a live room or provider credentials. Result reads validate the exact bytes before returning content, and a missing or changed result never permits resending a completed execution. This slice does not implement automatic retention/deletion, orphan-object recovery, paginated history or approved-prompt persistence. Downgrading to a v1-only App is unsupported after migration; back up the workspace before upgrading.

The workspace lease and persistence-failure safeguards passed full CI at 9cc5638, run 46641413074 (115 Swift tests, zero failures). Independent result storage and offline history subsequently passed in run 46647880330.

### Result capacity and interrupted writes

The result directory has an admission ceiling of 512 MiB logical bytes and 4096 files. The journal accounts for already-dispatching invocations at 16 MiB each before accepting a new dispatch. Existing data, orphan objects and temporary files count against usage. This is a logical admission policy, not a physical free-space guarantee or a hard post-write quota. An already-dispatched response is still preserved if possible. Existing data is never deleted automatically. The offline history shows usage and permits inspection of uncommitted objects only when their execution ID matches a journal entry with unknown outcome. These lack a committed integrity hash and must not become successful results or be replayed. Unknown files without a journal identity are counted, not shown as trusted responses. Explicit archival, retention and orphan reconciliation remain separate work.

The preceding independent result storage revision 02c03cd passed all four CI jobs in run 46647880330 (117 Swift tests, zero failures). Capacity and inspection subsequently passed in run 46651244236.

### Approved request recovery

After explicit owner confirmation, the workspace stores exact base requests in a separate private `ApprovedRequests/<budget-scope-id>.json` archive before pairing or claiming a step. Each file is limited to 16 MiB, with 128 MiB and 1024 files across the archive. The binding's persisted request fingerprints, provider/model, profile, plan and dependency grants remain authoritative. The owner-facing UI restores the exact requests, locks the restored plan inputs, and requires another explicit confirmation. No automatic dispatch, Hub upload or key storage occurs. The archive contains locally readable prompt text (not encryption at rest); the confirmation discloses this. Legacy bindings without an archive still require exact manual reconstruction. An interrupted write leaves the binding safe and manual recovery available. No automatic deletion or archive promotion is introduced.

Capacity and uncommitted result inspection passed all four CI jobs at 44842cb, run 46651244236 (120 Swift tests, zero failures). Request archive recovery passed at handoff HEAD `a6e7500` in run 46783502270.

## Goals

This phase closes the gap between the existing collaboration metadata ledger and safe, real Agent execution. It covers four capabilities:

1. Durable local execution journal and crash recovery.
2. Dependency-aware multi-Agent scheduling with bounded parallelism.
3. API cost budgets, deadlines, cancellation and classified failure recovery.
4. Local-only intermediate artifacts with explicit, auditable egress authorization.

The existing Hub collaboration ledger and blocked task placeholders remain the source of truth for plan metadata. Do not create a parallel task system and do not make placeholders executable as a shortcut.

## Baseline findings

- `hub/collaboration_store.py` persists run/step/dependency metadata, uses `BEGIN IMMEDIATE`, atomically reserves one step, applies a fencing token and increments a run-level call counter.
- The ledger deliberately stores no prompt, request body, Provider output, context or credential. `claim_step` refuses steps linked to blocked native task placeholders.
- `hub/collaboration_task_adapter.py` creates immutable blocked placeholders and protects them from legacy task mutations with SQLite triggers.
- `collaboration_run_create/get/cancel` are owner/room scoped control tools. The API explicitly returns `execution_enabled: false`.
- The existing Runtime stores Muse task delivery receipts in a local JSON file before retrying Hub completion. This protects a verified reply from being regenerated during delivery recovery, but it is not a general model-request journal.
- `AgentProviderClient` supports OpenAI Responses and Gemini Interactions text requests, cancellation checks before transport, bounded request timeouts, and normalized errors. It does not yet have a durable invocation ID, request journal, token/currency budget reservation, or restart recovery protocol.
- API and native-account test conversations are intentionally separate from group-chat context. Group publication already uses a human review/confirmation path; this must not be weakened.

## Non-negotiable invariants

### Exactly-once intent, at-most-once dispatch

A local system cannot guarantee exactly-once execution across a process crash and a remote model API unless the provider offers a documented idempotency contract that Pack can rely on. Therefore:

- Every logical model invocation has a stable Pack-generated `execution_id`.
- The invocation intent and request fingerprint are durably recorded before network dispatch.
- The journal transitions to `dispatching` and is flushed before bytes are sent.
- A completed response is durably committed locally before it can be surfaced or published.
- On restart, a record left in `dispatching` is treated as `outcome_unknown`, not as a failed request.
- `outcome_unknown` is never automatically resent. The UI offers inspect / mark abandoned / explicit new invocation; a new invocation gets a new ID and may incur a second charge.
- Replaying the same `execution_id` with a different request fingerprint is a hard conflict.
- A completed record returns the saved response without calling the provider again.

### Local-first data boundary

- Prompts, intermediate results, provider responses, tool outputs and execution journals remain under the Pack local Application Support data root by default.
- Files/directories are owner-only (directory 0700, files 0600); reject unsafe symlinks and unexpected file types.
- Do not place private prompt/result content in Hub task cards, room messages, audit details, crash logs or telemetry.
- Hub stores only opaque IDs, state transitions, hashes, token/cost aggregates and minimal execution metadata.
- Group publication is a separate egress operation: preview the exact payload, identify the target room, require explicit owner confirmation, and submit once. Never auto-retry an uncertain publication.
- Context grants are explicit, least-privilege, revocable and scoped to one run/step. A room membership is not a blanket grant to read a user's private workspace or another Agent's memory.

## Target architecture

### 1. Local Execution Journal

Introduce a local durable journal independent of Hub message/task content. Each record contains:

- execution ID, run ID/step key (optional for one-off chats), profile ID, provider ID and model ID;
- request fingerprint (SHA-256 over canonical request envelope; never the API key);
- lifecycle state: `prepared`, `dispatching`, `completed`, `rejected`, `outcome_unknown`, `cancelled_before_dispatch`;
- created/updated timestamps, timeout, attempt number, provider request ID and token usage;
- local result reference and integrity hash, not the full result in Hub;
- error classification safe for local diagnostics (no prompt, response, API key or raw HTTP body).

Persist state changes atomically and durably. The result file is written to a private local directory and synced before the journal marks the execution completed. Recovery must validate schema version, file type, permissions, result hash and request fingerprint. Corrupt records fail closed and remain inspectable; do not silently delete them.

A journal record is not a remote provider idempotency key. Where a provider supports a documented idempotency mechanism, use it only after separately verifying the provider's current contract and retention window.

### 2. Multi-Agent scheduler

Keep the DAG in `collaboration_store.py`. Extend the ledger only with execution metadata needed for coordination; do not add prompt/result columns.

- Ready steps are pending steps whose prerequisites are all succeeded.
- Dispatch ready steps up to a configurable global and per-provider concurrency limit.
- Use a single-winner atomic reservation and fencing token for each step.
- Separate a step's logical state from its worker process state.
- Persist execution ID before launching the provider call; link the ID to the step under the same SQLite transaction as reservation.
- A stale worker cannot commit after lease expiry, cancellation, reassignment or a newer fence.
- Independent worker steps may run concurrently; review and synthesis remain dependency-gated.
- Detect cycles and unknown dependencies before run creation.
- Stop scheduling immediately when the run is cancelled, expired, over budget or has a terminal failure.
- Do not run linked placeholder tasks through legacy claim/update APIs.

### 3. Budget, deadline and cancellation

Budget has two independent dimensions:

- hard request/call ceiling (existing `max_calls`);
- currency ceiling (new per-run amount in a selected currency, with a configurable safety reserve).

Cost calculation must use a versioned, explicit model pricing table. Unknown model pricing is not zero: require a user-set maximum request cost or block execution until a rate is configured. Record estimated cost before dispatch and actual cost after a response using provider-reported token usage. Do not claim actual cost where usage or pricing is unavailable.

Reserve estimated cost atomically before dispatch; release unused reservation on known pre-dispatch failure; reconcile to actual cost after completion. An unknown outcome retains its reservation until the user resolves it or provider billing evidence is available. Budget exhaustion blocks new dispatches but still permits local recovery and cancellation.

- Apply request timeout and whole-run deadline separately.
- Propagate cancellation to URLSession/process AbortSignal and stop scheduling new steps.
- Cancellation after dispatch does not imply the provider stopped generation or that no charge occurred.
- Classify errors into pre-dispatch, known provider rejection, retryable transport-before-send (only when proven), rate limit, timeout-before-dispatch, timeout-after-dispatch/unknown, invalid response and local persistence failure.
- Never automatically retry timeout-after-dispatch, connection loss after request transmission, malformed/incomplete responses or ambiguous provider outcomes.
- Retry policy is explicit, bounded, backoff-based and reserves a new attempt only when safe.

### 4. Egress authorization

- Local step results are not copied into Hub tasks or room messages.
- A run may create metadata-only task cards, but their text must never contain private context or results.
- A reviewer sees only the result explicitly granted to that reviewer, through a local workspace view.
- Publishing a final answer requires an owner-controlled preview and explicit confirmation bound to room ID, room generation and exact content hash.
- If target room, connection generation or content changes before confirmation, discard the confirmation and require a new review.
- Submit once. If acknowledgement is uncertain, show `publication_unknown` and require checking the target room; do not retry blindly.
- Audit records contain IDs, actor, target and hashes only, never the content.

## State model

Run states: `planned` -> `running` -> `succeeded | failed | cancelled | expired | budget_blocked | recovery_required`.

Step states: `pending` -> `reserved` -> `dispatching` -> `completed | rejected | outcome_unknown | cancelled`.

Publication states: `not_requested` -> `awaiting_owner` -> `confirmed` -> `published | publication_unknown | rejected`.

Terminal states are immutable except for explicit reconciliation metadata. A retry is a new attempt with a new execution ID, not a reset of a completed/unknown invocation.

## Delivery sequence

1. **Journal primitive**: implement atomic local persistence, stable execution IDs, request fingerprints, result integrity and crash recovery; test process-restart cases.
2. **Provider client integration**: require execution IDs for durable sends; journal before dispatch and result before return; cancellation and timeout classification; no blind retries.
3. **Cost ledger**: versioned pricing, reservation/reconciliation, unknown-outcome reservation retention, UI limits and warnings.
4. **DAG dispatcher**: add execution links and a trusted dispatcher; parallel ready steps, per-provider limits, fencing, restart reconciliation and failure propagation.
5. **Local artifact workspace**: result files, permission checks, explicit context grants and local review UI.
6. **Egress gate**: exact-payload owner confirmation, one-shot publication and uncertain receipt reconciliation.
7. **Integration and macOS acceptance**: crash injection at each state boundary, parallel DAG tests, budget races, cancellation races, offline/online recovery, room changes, private-data leakage scans, signed-app Keychain and file-permission checks.

## Acceptance criteria

- Killing Pack before dispatch never causes a provider request on restart until the user resumes.
- Killing Pack after dispatch but before response never silently repeats the provider request.
- Reopening a completed execution returns the locally persisted response and makes zero network calls.
- Reusing an execution ID with a different request is rejected.
- Two concurrent workers cannot reserve the same step or overspend the run budget.
- Independent DAG steps overlap; dependent steps do not start early.
- Cancellation stops future dispatch and terminates local work where possible; post-dispatch uncertainty remains visible.
- Unknown model pricing or missing token usage never produces a false zero-cost display.
- Private prompts/results are absent from Hub task cards, messages, audit records and logs.
- No result is published to a room without a current, explicit owner confirmation for the exact payload and target.
- CI covers state-machine and crash-recovery tests; a signed macOS build is separately tested on a real Mac.

## Out of scope for this slice

- Automatically importing provider-side private memories or account histories.
- Treating Native Account web sessions as background API workers.
- Automatically broadcasting intermediate thoughts or tool output to group chat.
- Promising exactly-once remote model execution without provider-side support.
