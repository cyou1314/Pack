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
No read can renew or reacquire a lock. A supervised client opts into a fenced
acquisition and passes the exact generation when releasing it. The old acquire
and release calls remain available for legacy Muse locks. Dispatcher force release
and task lifecycle changes still revoke the Hub lock and cannot confirm local
process quiescence.

DesktopHubSession uses a trusted transport before each operation and on
revalidation. A mismatch, lost connection, verification timeout or expiry revokes
the session and aborts pending work. The callback receives an AbortSignal so it
can cancel transport work. Claim tokens remain private to the transport.
Proofs describe Hub ownership at the time of verification. Local supervision,
target checks and process quiescence are required before enabling a real driver.

## Local supervisor

`DesktopSupervisor` reserves a fixed host lease before requesting a new fenced
Hub generation. It accepts an owner-approved grant through trusted Runtime
code and issues an opaque session handle. Each dispatch receives a new
execution ID, the session ID and the Hub generation. The supervisor checks
Hub ownership at start, before each action and periodically while active.
Independent timers cover the grant, Hub requests, operations and drain.
The driver must check the supplied guard at the point of effect.

Stop aborts before draining. The local lease is released only after the
driver confirms quiescence and all started driver calls have settled.
An unconfirmed stop stays in recovery_required. A trusted caller can retry
exit confirmation in the same process. A dispatched operation interrupted
without a confirmed result reports desktop_outcome_unknown and is never
replayed. The Hub only receives task and lock metadata through the supplied
transport.

The file lease uses exclusive creation in one owner-private canonical host
directory. One boot identity defines one lock path. A leftover marker prevents
same-boot takeover, including after an abrupt Runtime exit. A verified host
reboot provides a fresh namespace and leaves prior markers untouched. No PID
from a marker is used to decide recovery or send a signal. Production setup
must provision the directory on a local filesystem with trusted parent
directories. No application entry point provisions it or starts the supervisor
in this slice. Legacy Muse desktop actions still require coordination before a
real driver is enabled.

## Driver contract

`ComputerUseDriver` admits only simulated trusted adapters at this stage.
It declares observation and state-changing capabilities separately. An adapter
implements health, startup, window resolution, named actions, and stop.
A process-based adapter reports unexpected exit with the startup exit promise
and confirms process-tree quiescence on stop. The supervisor exposes
metadata-only status. Cancellation reaches adapter operations through abort
signals. An adapter must check the guard immediately before any effect.

A request selects an opaque window ID. The driver reads the application,
window and process instance from the adapter and checks them again before
dispatch. Clicks are window-relative, and key presses use a fixed allowlist.
Text, AX depth, node count, field lengths and screenshot bytes are bounded.
Capture returns only in-memory window pixels. AX results contain role, label
and children. Results stay with the trusted local caller. No shell, script
interpreter, screenshot path, provider credential or chat publication is
part of this interface.

The simulated backend works without a provider, desktop privileges or temporary
screenshots. Runtime CI runs the Computer Use tests in its existing
`runtime/tests/*.test.mjs` suite. Tests also exercise independent Runtime
processes and an isolated process group whose child outlives its leader.
The existing bounded process runner can require evidence that its group is
empty before reporting completion. A surviving group or an inconclusive
probe must keep control in recovery. A production adapter must prevent
processes from escaping that group and separately confirm OS-side activity.
