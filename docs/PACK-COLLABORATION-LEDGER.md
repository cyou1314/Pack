# Pack Collaboration Ledger

## Scope

The collaboration ledger is a persistent metadata layer for the bounded plans
created by `hub/collaboration_policy.py`. It records the run, its role steps,
dependency edges, deadline, call budget and guarded step transitions.

The task-binding slice creates one native Hub task per DAG step in the same
SQLite transaction as the run, dependency edges, task-card messages and audit
rows. These are metadata-only placeholders in `blocked` state with
`fail_class='collaboration_hold'`; they are not executable tasks. This is
intentionally **not** a live collaboration dispatcher: it does not invoke
Providers, publish Agent output, grant tools, or share private context. The
fencing token returned by `claim_step` is an internal concurrency token and
must never be exposed as a user credential.

## Data boundary

The schema stores only:
- Hub room, source-message, owner and member identifiers;
- collaboration mode, step keys, role names and dependency edges;
- lifecycle state, call-budget counters, timestamps and internal fencing tokens.

It does not store message bodies, prompts, Provider output, private memories,
credentials, API keys, context packages or raw collaboration request bodies.
The generated task title/body contain only a role, step key, run ID and an
explicit execution-disabled notice; source-message content is never copied.
The source message is referenced by ID and must be an active chat authored by
the installer-provisioned `owner` member in the same room when a new run is
created. The Hub `dispatcher` token is a service identity, not the human owner. Its edit revision timestamp is
pinned as metadata; editing or deleting the source invalidates the run on the
next ledger transition, without copying the message body into the ledger.

## Consistency and safety

- Hub SQLite connections enable foreign-key enforcement.
- Run creation and native task binding require one caller-owned
  `BEGIN IMMEDIATE` transaction; rollback removes the run, tasks, task cards
  and audit rows together.
- Every pending DAG step has exactly one immutable native Hub task link.
- A reservation is inert by default. `execution_enabled` starts false and can
  be enabled only by the authenticated owner; it is reset on every terminal
  transition. Existing database rows migrate to disabled by default.
- Linked tasks remain blocked and are protected by SQLite triggers: legacy
  claim/update/review/retry/transfer/urgent/cancel/delete paths cannot mutate
  them. Only the collaboration adapter can claim a linked ledger step.
- A step claim is single-winner, dependency-gated and bounded by the run's
  call budget. The assigned member supplies a random 32-hex claim request ID; retrying
  the same claim request ID after a lost response returns the same fence without
  spending the call budget twice. The fence is returned only to that member.
- Step completion requires both the current fence and the assigned member ID;
  another member cannot complete a step even if it obtains a stale fence.
- On successful run completion, the immutable placeholder is closed as
  `done` through a one-time SQLite authorization. Failed/cancelled/expired
  runs close placeholders as `cancelled`. Legacy task APIs remain blocked.
- A run is idempotent by `(room_id, source_message_id)`; a changed plan or
  deadline for the same source message is rejected.
- A failed step fails the run and cancels other pending/running ledger steps.
- Only the run owner can enable or logically cancel it.
- Removed members, read-only members, disabled external members and external
  members bound to another room cannot claim or complete a step.
- Editing/deleting the source chat or archiving its room logically cancels an
  active run on the next ledger transition; the expiry sweep also cancels runs
  in archived rooms. Archived rooms cannot start new runs.
- Expiry is logical bookkeeping only; it does not prove that external work has
  stopped. This slice cancels only blocked metadata placeholders; it does not
  cancel or prove termination of any Provider process.

## Next integration boundary

The Hub-side control plane now exposes explicit owner opt-in and member-fenced
step transitions, but it is still **not a live Provider dispatcher**. Before
the Pack macOS app can execute a run, the local runner must:

1. Resolve each Hub member ID to exactly one device-local Agent binding and
   validate the profile is official API mode, chat-enabled and still eligible.
2. Verify the local API credential exists, the Provider adapter is implemented,
   and the model/usage limits are acceptable before enabling the run.
3. Build a bounded context package from the owner-authored source message and
   only the dependency outputs explicitly required by the step. Do not inject
   private account memory, browser cookies or unrelated chat history.
4. Call `collaboration_run_enable` only after the owner confirms execution;
   each local Agent then uses its own member token to claim and finish its
   assigned step. Fencing tokens remain in process memory and are never shown
   as credentials or written to Provider prompts.
5. Keep Provider output and intermediate artifacts local by default. The Hub
   receives lifecycle metadata only; final room publication remains an
   explicit owner-controlled action.
6. Handle cancellation, deadline, process termination and uncertain Provider
   outcomes without blind retries. A claimed step that cannot be safely
   reconciled must fail/stop the run rather than silently execute twice.
7. Add context grants only as a separate, explicit, least-privilege and
   revocable mechanism. This metadata schema must not become a memory store.

Legacy chat and unlinked task behavior remain unchanged. Linked collaboration
placeholders cannot be claimed or mutated through legacy task APIs.


## Hub control tools

- `collaboration_run_create`: owner-only; accepts a room, an owner-authored source chat ID, mode, distinct Agent member names, a bounded call budget and a 60–3600 second deadline. It atomically creates the ledger run and blocked native task cards. Repeating the same request for the same source message returns the original reservation; changing its plan is rejected.
- `collaboration_run_get`: returns metadata, linked task IDs and the current execution gate to authenticated room members; external members are restricted to their bound room.
- `collaboration_run_enable`: owner-only explicit opt-in. A new reservation remains disabled until this tool succeeds.
- `collaboration_step_claim`: assigned internal member only; requires a caller-generated 32-hex `claim_request_id`, claims a dependency-ready linked step and returns its internal fence. Repeating the same claim request ID is safe after a lost response.
- `collaboration_step_finish`: assigned internal member only; requires the current fence and records success/failure without storing Provider output.
- `collaboration_run_cancel`: owner-only; atomically cancels the run and its still-held task placeholders.

The installer-provisioned human `owner` is never eligible as an Agent execution member. Enabling the ledger gate does not itself invoke a Provider; the local macOS runner is still a separate integration.
