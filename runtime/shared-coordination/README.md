# Shared Hub coordination core (isolated prototype)

This is a standalone, no-spend experiment. It is not connected to the App,
Hub routes, Drive, task imports, package manifest, or any provider. Paid and
remote execution remain disabled. Run with Python 3.12 and the Hub's
cryptography dependency:

```sh
cd runtime/shared-coordination
python -m unittest -v
```

One private database represents one independently provisioned owner/workspace
boundary for this experiment. A trusted operator provisions it and enrolls two
unrelated Ed25519 device public keys through an in-process administrative API.
Devices sign the pinned ledger identity, bounded issuance time, sequence,
action, stable origin, reviewed payload digest and fence. One transaction
checks membership, freshness and sequence and updates the task. Device keys
are tombstoned rather than reused; no private keys, content or credentials are
stored. A lease that has never started may be reassigned with a higher fence.
Once a start is recorded the task cannot be claimed by another device, even
after expiry, loss of the response, restart or revocation. The current device
can finish while authorized. A revoked device's unresolved task stays blocked.

This is an in-process contract, not a secure network transport or an execution
gateway. Callers do not get permission to issue real work from any response.
Before connecting an App, add explicit provisioning with a pinned server
identity (separate from the database identity), authenticated enrollment,
owner/workspace binding, rate limits, and tests across isolated processes and
transport disconnects. Before any billed work, require a separately approved
sole egress, independent rollback protection, provider-side accounting and
reconciliation. Copying an older snapshot of this same database is not
detected by its identity. Do not run against production data.
