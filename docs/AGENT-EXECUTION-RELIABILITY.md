# Pack Agent Execution Reliability

This document defines the next execution-system work for Pack v2. The local Mac is
the execution authority; the Hub is a collaboration and publication boundary, not
the source of truth for whether a Provider request was sent or completed.

## Invariants

1. Every Provider invocation has a stable local operation ID.
2. The local execution journal is persisted before a Provider request is dispatched.
3. A completed response is persisted locally before it is returned to the UI or made
   eligible for publication.
4. A request found in dispatching after restart becomes outcome_unknown. It is
   never automatically sent again.
5. Reusing an operation ID with different request content is rejected.
6. A successful operation ID returns its saved local response without another API call.
7. Prompts, intermediate results, private context and API credentials are not written
   to Hub messages or collaboration metadata.
8. Group publication remains a separate owner-reviewed action.

## P0 — Local execution journal

Implemented in this slice for official API chat calls and native-account browser sends:

- One JSON record per operation under
  ~/Library/Application Support/Pack/Agents/Executions.
- The parent and execution directories are private (0700); records are private
  (0600). API keys are never written to the journal.
- Each record stores the request, request fingerprint, lifecycle events and response
  text on the local Mac. Provider request IDs and token usage are recorded when the
  Provider exposes them; native browser sessions leave unavailable usage unknown.
- State transitions are prepared -> dispatching -> succeeded|failed|cancelled.
  A timeout, transport loss, cancellation after dispatch, incomplete response, or
  crash during dispatch is treated as outcome_unknown.
- dispatching is written before entering the HTTP transport. On startup, unfinished
  dispatches are conservatively reconciled to outcome_unknown.
- A repeated operation ID returns a saved success or blocks on an uncertain/terminal
  record. It does not issue a second Provider request.
- A new operation for a profile with an unresolved prior dispatch is also blocked at
  the journal layer unless the owner explicitly acknowledges the uncertainty.
- Native browser sends use the same journal boundary: the request is persisted before
  the send action, a captured reply is persisted before display, and a timeout or
  cancellation after the click is treated as outcome_unknown.
- Both API and native-session UIs restore saved successful output and require explicit
  acknowledgement before a new call after an uncertain outcome.

The guarantee is deliberately at-most-once automatic dispatch, not exactly-once
Provider execution. If the process dies after the Provider accepts a request but
before the response is committed locally, Pack cannot infer whether the Provider
generated or billed it. The safe recovery is to preserve the uncertain record and
require a deliberate new operation ID after the user checks Provider history.

## P1 — Multi-Agent scheduler and dependency execution

Core scheduler implemented for local official-API Agent profiles:

- AgentExecutionPlan validates unique step IDs, dependency references, cycles,
  step count, output limits and global parallelism before any Provider call.
- Independent steps run in bounded parallel waves. A profile runs at most one step
  at a time; dependent steps wait until every predecessor succeeded.
- Each Hub run ID/step-key pair receives a deterministic operation ID. Replaying the
  same plan restores successful outputs from the P0 journal without another Provider call.
- Dependency outputs are passed directly from local journal-backed responses to
  downstream steps. They are not sent to Hub.
- A failed step stops later dependent waves. Successful peers in the same wave remain
  recoverable from the local journal.

Hub claim/finish backend primitives are now present, but execution remains disabled:

- Added owner-only `collaboration_step_claim` and `collaboration_step_finish`
  tools with fencing tokens. They accept only step metadata and a boolean outcome;
  prompts, Provider outputs and private memory are never sent to Hub.
- Linked task placeholders remain blocked through legacy `task_claim` and mutation
  APIs. Terminal run transitions clean up the placeholders without uploading results.
- The Hub continues to return `execution_enabled: false`; these tools do not dispatch
  Providers and are not yet called by the Mac app.

Still pending before Hub collaboration can execute:

- Convert Hub collaboration snapshots into local plans only after every Agent profile,
  Hub member binding, capability, access mode and credential readiness is revalidated.
- Add local run coordination, durable local fence storage, source-message recovery,
  interrupted-run reconciliation and explicit final-result publication UI.
- Add an owner-confirmed recovery path for a claimed step whose local process stopped;
  never silently rotate a fence or retry an uncertain Provider call.
- Preserve current Hub collaboration placeholders as blocked until the Mac app's
  collaboration-aware execution adapter is complete. Do not enable legacy task
  mutation paths as a shortcut.

The scheduler core and Hub claim/finish primitives are not yet connected to a
user-facing group execution command.

## P2 — Budget, timeout, cancellation and recovery

Next implementation:

- Reserve a per-run and per-profile budget before dispatch. Track input/output tokens
  and actual Provider usage when returned.
- Use a versioned, source-attributed model price catalogue for USD estimates. If a
  model has no verified price entry, show cost as unknown and require a token budget
  or an explicit user override; do not invent prices.
- Enforce max output tokens, request timeout, run deadline, total call count and
  parallel-call limits before the request is sent.
- Cancellation before transport dispatch is safely cancelled; cancellation or
  timeout after dispatch is outcome_unknown unless the Provider confirms termination.
- Retry only errors proven to be pre-dispatch or explicitly safe to retry. Never retry
  an uncertain Provider outcome automatically.
- Keep API spend separate from native-account subscription quota; do not represent
  unknown native usage as a dollar amount.

## P3 — Local-only intermediate data and publication boundary

Next implementation:

- Store prompts, intermediate Agent outputs, context packages and working artifacts
  in the local Pack data directory by default.
- Hub receives only the minimum task metadata required for collaboration. It does not
  receive private prompts, intermediate results, API responses, local paths, or
  personal memory by default.
- A final result may enter a group only through the existing explicit publication
  review, after the owner selects the target room and confirms the content.
- Publication is a separate operation with its own idempotency and uncertain-delivery
  handling. A local execution success must never imply group publication success.
- Context sharing between Agents is an explicit, scoped, revocable grant. The default
  is no cross-Agent context sharing.

## Acceptance gates

- Crash before dispatch: replaying the same stable operation ID resumes the prepared
  operation without a duplicate call; the UI never invents a replacement ID silently.
- Crash during dispatch: restart marks the operation uncertain and does not call again.
- Crash after response persistence: restart restores the saved response without a call.
- Same operation ID and same request: returns saved output; Provider call count remains one.
- Same operation ID and different request: rejected.
- Timeout/cancellation after dispatch: no automatic retry.
- Dependency failure/cancellation: dependent steps do not start. The current scheduler
  lets already-running peers in the active wave settle, then stops later waves (including
  unrelated steps); a configurable continue-independent policy remains future work.
- Budget exhaustion: no new Provider request is dispatched.
- Private intermediate data is absent from Hub messages, task cards, collaboration
  ledger rows and group publication until explicit approval.
