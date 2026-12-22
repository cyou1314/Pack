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
- Linked tasks remain blocked and are protected by SQLite triggers: legacy
  claim/update/review/retry/transfer/urgent/cancel/delete paths cannot mutate
  them. The ledger-only `claim_step` primitive also refuses linked steps.
- Terminal run cancellation/expiry synchronizes held task placeholders to
  `cancelled` through a narrowly authorized internal transition.
- A run is idempotent by `(room_id, source_message_id)`; a changed plan or
  deadline for the same source message is rejected.
- Step reservations are single-winner, dependency-gated and bounded by the
  run's call budget.
- A failed step fails the run and cancels other pending/running ledger steps.
- Only the run owner can logically cancel it.
- Removed members, read-only members, disabled external members and external
  members bound to another room cannot claim or complete a step.
- Editing/deleting the source chat or archiving its room logically cancels an
  active run on the next ledger transition; the expiry sweep also cancels runs
  in archived rooms. Archived rooms cannot start new runs.
- Expiry is logical bookkeeping only; it does not prove that external work has
  stopped. This slice cancels only blocked metadata placeholders; it does not
  cancel or prove termination of any Provider process.

## Next integration boundary

Before live execution is enabled, a trusted Hub adapter must:
1. Authenticate the dispatcher/owner and verify source-message provenance.
2. Resolve active room members, Agent identity, access mode, credentials and
   current Provider readiness on every dispatch.
3. Replace blocked placeholders with a collaboration-aware claim/execute
   adapter only after Provider readiness, context grants and fencing are bound.
4. Add explicit guarded transitions for claim, working, submit, review, retry,
   transfer, timeout and cancellation; legacy mutations must remain blocked.
5. Reconcile Hub task terminal states into the ledger with fencing and Outbox
   delivery; uncertain Provider outcomes must not be blindly retried.
6. Keep context grants explicit, least-privilege, revocable and outside this
   metadata-only schema.

Legacy chat and unlinked task behavior remain unchanged. Linked collaboration
placeholders remain blocked and fail closed until the collaboration-aware
execution adapter is complete.


## Hub control tools

- `collaboration_run_create`: owner-only; accepts a room, an owner-authored source chat ID, mode, distinct Agent member names, a bounded call budget and a 60–3600 second deadline. It atomically creates the ledger run and blocked native task cards. Repeating the same request for the same source message returns the original reservation; changing its plan is rejected.
- `collaboration_run_get`: returns metadata and linked task IDs to authenticated room members; external members are restricted to their bound room.
- `collaboration_run_enable`: owner-only explicit opt-in. It sets `execution_enabled=1` on an active run and is idempotent; stopping, failing, succeeding or cancelling the run closes the switch again.
- `collaboration_step_claim`: assigned internal Agent member only; claims one held step after the owner enabled the run. The caller-supplied `claim_request_id` (32 lowercase hex) is both the fence and the idempotency key: repeating it for the same member returns the original fence, any other value loses.
- `collaboration_step_finish`: assigned internal Agent member only; accepts one completion matching the member and the current fence. A wrong member, a stale fence or a disabled run is rejected.
- `collaboration_run_cancel`: owner-only; atomically cancels the run and its still-held task placeholders.

The explicit switch governs only these three step tools. Runs bound to a paired
executor keep the signed-command protocol (`collaboration_executor_command`) and
are never claimable through `collaboration_step_claim`, whether or not the
switch is on. Enabling a run does not make its native task placeholders
claimable through legacy task APIs; the placeholders stay `blocked` with
`fail_class='collaboration_hold'` until the run reaches a terminal state.

The installer-provisioned human `owner` is never eligible as an Agent execution member. A reservation is not evidence of Provider readiness or permission to execute.
