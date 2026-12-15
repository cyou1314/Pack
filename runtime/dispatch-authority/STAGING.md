# Isolated dispatch staging

This is a **negative admission test**, not a provider gateway. There is no
production switch, remote endpoint, portable lease, account login, provider
key, or successful assistant response. A Drive directory or heartbeat is not
an authority. Restored jobs remain blocked before staging or live execution.

## Run offline from a checkout

With Python 3.12 and Node 22 available, no service or credentials required:

```sh
node --test runtime/tests/workspace-dispatch-authority.test.mjs runtime/tests/workspace-dispatch-staging.test.mjs
```

On a macOS Swift development host with Python 3.12 on PATH:

```sh
swift test --package-path app --filter WorkspaceAuthorityDispatchTests
swift test --package-path app --filter AgentLongTaskQueueTests.testImportedPaidQueueCannotResumeEvenWithCredentialsOrAnEmptyCheckpoint
```

The new queue test runs under DEBUG only; a missing filter or skipped case is
not evidence. Require both the passing test and the "PASS staged queue" witness.
The runtime staging test must emit "PASS staging gateway: 3/3". The older
5-case SQLite suite covers crash/commit boundaries and transfer fencing.

## Scope of the proof

- Two isolated fresh queues intentionally share the same reviewed step ID.
  The ordinary queue, approval, budget reservation and execution journal run.
  In this test only, a dedicated transport enters the shared host from
  `AgentProviderClient.sendClaimed`, without resolving credentials or falling
  back to HTTP. The transport can only report possible, blocked or unavailable.
- The harness sets up a separate private host directory, pins a SQLite ledger
  and preapproves the exact scope, original step, task, profile, quoted request
  fingerprint and USD reservation. Two independently started host processes
  share that one database. Only trusted harness code chooses the device slot.
  The client envelope has no action selector or administrative capabilities.
- After consuming an unexpired fence, the host commits unknown **before**
  appending the original UUID to a local witness file. The witness is the
  entire simulated outbound attempt. Failed appends still require review.
  A second presentation of the same origin cannot release or settle it.
  Local journals reflect the same uncertain operation, not two independent
  charges. They must not be summed as an account ledger.
- These processes share an OS user. Input validation is real; device identity,
  administrative approval and account ownership are synthetic. Do not expose
  the fixture script to clients. Do not clone the database or put it on a
  shared drive. A prior database copy can have the same pin and older state.
- No real cross-device paid execution is enabled. That requires an authenticated,
  separately administered, rollback-protected authority that owns the **only**
  provider egress, checks current account and pricing at that boundary, and
  reconciles verified receipts. A client-side check cannot guarantee this.
