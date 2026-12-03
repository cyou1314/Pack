# Computer Use (simulated runtime)

The Runtime modules provide local authorization, Hub fencing, host supervision
and a simulated driver. Pack has no enabled real desktop adapter or Agent tool.

- Keep the existing Hub `desktop_acquire` / `desktop_release` coordination
  mechanism, including its external-member restrictions. The local primitive
  is an additional owner-grant gate, not a second Hub lock or a substitute.
- Trusted owner UI must explicitly authorize a local Profile UUID, task ID,
  authenticated member and claim, a single window identity (bundle ID,
  per-window ID and process instance), exact operation list, duration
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
- The supervisor checks current Hub lock/task ownership before each operation
  and before returning a result. The driver checks the simulated window
  and process identity and enforces payload/output bounds. The debug App
  fixture provides visible status and a stop control.
- Status contains only phase, in-flight flag and remaining action count.
  No screenshot, typed text, UI content, model output or tokens are persisted
  or sent to Hub by this module.

The in-process policy relies on host supervision for cross-process exclusivity.
A production runtime still needs owner approval wiring, coordination with
legacy desktop users and macOS acceptance on synthetic data.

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
Hub ownership at start, before each action, before returning its result and
periodically while active.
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

The grant pins one opaque window ID for the lifetime of that window,
scoped to its application and process instance. The selector must match the
approved ID. The policy checks the adapter's resolved identity against the
approval, and the driver checks the identity before dispatch and after
observation. A reopened window requires a fresh ID and approval. Clicks are window-relative, and key presses use a fixed allowlist.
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

## Agent capability binding

The Swift Agent registry exports a small declaration based on provider mode
support and the existing Profile capability set. The declaration contains
only Profile ID, connection mode and the two capability flags. Production
catalog entries leave desktop support absent. Native and API account storage
and credentials remain separate.

The local JavaScript broker first checks that the trusted scheduler marked
the task as requiring a desktop. A headless task returns without resolving
Hub bindings or taking a host lease. For a desktop task, Pack supplies the
local owner grant and resolves the authenticated Profile, member and current
task claim. It consumes the original confirmation once, snapshots its scope
before resolving the binding and requires the resolved claim to match the
approved claim. The supervisor binds the running session to the newly
verified Hub generation. The broker sends only the three fenced desktop coordination
calls over an authenticated, one-attempt, cancellation-aware transport.
It returns a scoped local handle. An expired handle cannot run operations
or stop a newer session. Publication still requires Pack's existing local
approval/export path. The broker has no group publishing endpoint and is
currently exercised with simulated providers, a simulated Hub transport,
and a simulated desktop. No provider or group gains desktop authority
from declaring this feature.

## Developer App fixture (third slice)

The debug App exposes a dedicated opt-in sheet only when PACK_DESKTOP_FIXTURE=1,
PACK_DESKTOP_FIXTURE_NODE and PACK_DESKTOP_FIXTURE_REPO are absolute developer
paths. No production provider declaration was changed. The sheet previews a fixed
synthetic Agent, task, window, readAX-only grant and deadline; explicit local
confirmation launches the Node fixture through private pipes, not shell or IPC
listener. No account, real Hub, screenshot or AX content enters the transport.
The fixture uses the existing broker, Supervisor, simulated driver and lease in a
separate private fixture namespace. Stop is sent immediately, the UI refuses new
actions and requires both a terminal idle receipt and process exit before allowing
another grant. Unknown outcomes are not retried. This is not yet the real App-to-Hub
claim binding, signed helper or live desktop backend. Do not enable real control.

### First Mac smoke test (no system permissions)

From an isolated checkout at the exact passing CI commit, sign in to a
dedicated macOS 14+ test account with Node 22 and Xcode command-line tools
available. From the repository root, run:

```sh
bash app/prepare-desktop-smoke.sh
```

This prepares and strictly verifies the debug App and both independent test
bundles in a fresh temporary directory. It verifies that the helper rejects
action commands and its non-prompting permission check returns only two
booleans. Either Boolean value is a snapshot, not a test outcome; do not
grant any permissions if a value is false. No apps are opened by the script.
A permission prompt is unexpected: decline it and record which step showed it.

Run the launch command emitted by the script. In Agent Management, open
the Computer Use fixture and verify these checkpoints in order:

1. Decline authorization: the view stays idle and the read button is disabled.
2. Grant explicitly: the view reaches active. Use the simulated read and check
   that it displays a receipt.
3. Stop: new reads are disabled; the view returns to idle after exit.
4. Grant again and stop once more: the fresh session does not reuse the
   previous grant or operation.

Record the commit, macOS version, architecture, the four outcomes and whether
a permission prompt appeared. Do not include any account or window content.
Quit the test App and remove the temporary bundle directory printed by the
script when done. Do not blindly delete a same-boot lease marker; follow the
existing reboot recovery model if exit cannot be confirmed.

This is an opt-in GUI smoke test on physical macOS using simulated desktop
data. It does not verify native window reads, permission grants, screenshots,
desktop mutation or any production Agent integration.

Runtime subprocess tests: `node --test runtime/tests/computer-use-app-fixture.test.mjs`.
GUI interaction and signed test helper require separate Mac acceptance.

The debug presentation model is now in PackCore so the Swift suite can exercise
exactly the process transport used by the confirmation and Stop buttons. macOS CI
provisions Node 22 and runs these tests, not just a source-level mock. The tests
verify disabled default, explicit start/observation/stop and stop during startup.
On a development Mac, set PACK_DESKTOP_FIXTURE_TEST_NODE to the absolute Node 22
binary before swift test --package-path app. Visual SwiftUI interaction remains a
manual acceptance item; the automated tests exercise the underlying model.

The fixture canonicalizes its dedicated directory using Node's realpath after
rejecting a symlink at the directory itself (macOS Foundation may return /var
instead of /private/var). This does not change production lease path policy.
Startup failures return only allowlisted diagnostic codes. The Swift reader
consumes stdout serially and treats malformed or missing exit receipts as recovery.

The Swift pipe reader uses POSIX short reads rather than a potentially
buffer-filling Foundation read. Explicit confirmation is forwarded only after
the child's awaiting_authorization handshake; a five-second startup watchdog
requests stop if active is never received. The original observation/stop test
remains unchanged, with a separate live short-status regression test. Invalid
protocol receipts are latched as recovery even if an idle receipt follows.

## Authenticated desktop Hub transport

`hub-transport.mjs` provides a dedicated task-scoped MCP transport for the existing
broker. It pins the Pack Hub URL allowlist, accepts only an existing member token
and exact task claim, sends only the three fenced desktop tools, uses a separate
MCP session, refuses redirects, bounds reply size and request duration, propagates
cancellation, and never retries a tool call or forwards raw errors. A lost acquire
reply may leave the remote lock until task cleanup; do not reacquire blindly.

Runtime tests cover the restricted wire protocol. Hub CI also launches a real
isolated temporary Hub on the fixed loopback port 8794, creates a synthetic member
and task claim, and drives the existing broker/Supervisor/simulated driver with the
authenticated transport; the fixture also checks that an invalid claim is denied.
Secrets pass to the test child only through stdin. Run on an isolated development
host with Node 22, Python Hub CI dependencies and unused port 8794:
`python hub/test_desktop_runtime_transport.py`. The debug App still uses its
in-memory Hub fixture: an actual trusted App claim handoff and member-vault binding
are not yet connected. No real desktop or production provider is enabled.

## Trusted App claim handoff (debug foundation)

PackCore resolves an already-held claim against the exact Agent registry
capability declaration, local Hub member binding and member-token vault. It
rechecks the declaration and binding after the vault read. The encoded handoff
is forwarded only after explicit start and child readiness, over the existing
private pipe. The authenticated fixture mode is loopback-only and uses the same
simulated window and readAX-only grant; it cannot fall back to the in-memory Hub.
The default App sheet still uses its synthetic offline mode. No production
scheduler claim receipt or eligible production provider is wired into the UI.
The Python Hub wire regression additionally exercises the actual App child
protocol and automatic revocation on task cancellation. Swift tests exercise
the registry/vault resolution; actual Swift-to-Hub UI acceptance remains pending.

### macOS CI integration

The dedicated `python hub/test_desktop_swift_app.py` step runs after
`swift test --package-path app` (Node 22 and Hub CI dependencies required).
It creates an isolated loopback Hub, a synthetic member and a real task claim;
only a private temporary receipt file is supplied to the Swift test process.
The test resolves the exact registry/vault binding, calls the actual App model's
explicit-confirmation entry, observes the synthetic window and stops. It checks
process exit and lease cleanup; the runner checks actual Hub lock acquisition
and release audit events. No actual GUI or system permissions are involved.
Run only on an isolated test machine with port 8794 unused. The normal offline
Swift suite skips this one integration test; the dedicated CI step requires
it to execute and pass. Production dispatch remains disabled.

## Independent macOS read-only helper foundation

The separate Swift package at `app/desktop-test-helper` is not a dependency of
PackApp, not distributed by the installer, and not accepted by ComputerUseDriver.
It includes a one-shot bounded operation binding (session, execution, generation,
target, action), native AX identity pinning for a dedicated synthetic bundle and
unique window nonce, and a conservative structural AX summary. It checks app
instance equality, exact bundle path and launch time, AX element identity and
window membership. The one-shot operation gate runs before AX discovery. Each
AX message uses the smaller of 250 ms and the time remaining on the operation
deadline. The result contains only two bounded integers (node count and maximum
depth). It reads no AX values or labels.

The separate fixture bundle `com.cyou.pack.desktop-test-window` contains two
resizable synthetic windows with the same title, different contents and an
independent AX nonce for each window instance. Close either window and choose
Show Test Windows (⌘N) to create a replacement with a fresh nonce. Relaunching
the fixture creates a new process instance and two new nonces.

The helper CLI accepts only `--preflight` for non-prompting AX and screen recording
permission checks. The supervisor-to-native transport and screenshot backend
are pending. AppKit's `NSWindow.windowNumber` uses a different identifier
contract from the window server. A ScreenCaptureKit implementation needs a
verified association between the authorized AX element and its `SCWindow.windowID`.
Until then, capture is denied. See [AppKit windowNumber](https://developer.apple.com/documentation/appkit/nswindow/windownumber)
and [ScreenCaptureKit windowID](https://developer.apple.com/documentation/screencapturekit/scwindow/windowid).

The first Mac smoke preparation above builds and verifies both bundles.
The helper package can also be tested separately with
`swift test --package-path app/desktop-test-helper`. CI runs the same smoke
preparation entry point plus these unit tests. Actual TCC grant behavior and
native window operation acceptance remain separate; do not grant permissions
for the first smoke test.
