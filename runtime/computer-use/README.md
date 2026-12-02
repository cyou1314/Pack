# Computer Use: local authorization primitive (experimental)

First incremental implementation after local API execution reliability. No desktop
operation is executable through this module: it is an in-process state machine
for a future trusted Pack desktop adapter, not an Agent tool or IPC endpoint.

- Keep the existing Hub `desktop_acquire` / `desktop_release` coordination
  mechanism, including its external-member restrictions. The local primitive
  is an additional owner-grant gate, not a second Hub lock or a substitute.
- Trusted owner UI must explicitly authorize a local Profile UUID, task ID,
  authenticated member, exact bundle ID list, exact operation list, duration
  (at most 5 minutes), and action count (at most 100). These experimental
  limits are not release defaults. The caller must not accept self-reported
  identity or raw approval messages from a model or group member.
- Default deny; no wildcard apps, shell, raw JS, unrestricted screenshots or
  implicit write/observation grants. `captureWindow` means a verified
  application window only; a backend must deny if isolation is unavailable.
- A single session permits at most one in-flight operation. An opaque
  in-process capability and operation ticket reject stale or mismatched use.
  Stop invalidates further actions and aborts the pending operation signal;
  access remains busy until the trusted backend confirms quiescence.
  Never call finish merely because a request timed out.
- Time is monotonic. Expiry is checked on policy calls; the host must
  independently schedule deadlines and enforce returned remainingMs while
  a backend operation runs. There is no background timer in this primitive.
- The trusted host must check current Hub lock/task ownership before each
  operation, revoke on lost authorization, verify actual window and process
  identity at action time, enforce per-action payload/output bounds and show
  owner-visible activity and stop controls. No such integration exists yet.
- Status contains only phase, in-flight flag and remaining action count.
  No screenshot, typed text, UI content, model output or tokens are persisted
  or sent to Hub by this module.

This is not a cross-process lease or a security boundary against arbitrary code
inside the runtime. A single trusted supervisor must own the gate, enforce
process-tree quiescence across crash/restart, and coordinate with existing
desktop users before any real backend is enabled. Any unknown outcome must
block handover pending reconciliation; no automatic action replay.

Next: trusted Hub lease adapter and revocation, host-side deadline/stop
supervision, fake backend integration, explicit local UI approval, then
macOS TCC and target-window isolation acceptance on synthetic data. Do not
install a new backend, request TCC permissions, or enable real Agent desktop
operations as part of this slice.

Test: `node --test runtime/tests/computer-use-session.test.mjs`.
The existing Runtime CI test glob includes this file.

## Hub proof integration (second slice)

Hub now generates an opaque random generation on each fresh desktop lock acquisition.
Idempotent acquire retains it; legacy held locks have no generation and are not
eligible for local authorization until released. No-argument desktop_status keeps
its old shape. With task_id, claim_token, generation, it checks the authenticated
member, live task claim, unexpired lease and exact generation in one read-only query.
No read can renew or reacquire a lock. DesktopHubSession consumes a trusted transport
callback before each operation and on explicit revalidation; mismatch, lost connection
or expiry revokes the local session, aborting pending operations. It does not acquire
or release locks itself, and does not expose claim tokens to its caller or persist
credentials. The supervisor must supply bounded RPC timeouts and poll during work;
this is not a push revocation channel. A proof is a point-in-time check, not atomic
with the subsequent OS action. Existing legacy users can release/force-release the
Hub lock without waiting for local quiescence; do not enable any real backend until
cross-process supervision, fenced release/hand-over, and continuous stop/deadline
handling are in place. No Agent or App wiring is enabled by this slice.
