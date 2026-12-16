# Shared Hub coordination core (isolated prototype)

This is a standalone, no-spend experiment. The Swift diagnostic can reach a disposable loopback HTTPS fixture in XCTest.
There is no entry point in the live App, production Hub routes, Drive, task imports,
package manifest or any provider. Paid and
remote execution remain disabled. Run with Python 3.12 and the Hub's
cryptography dependency:

```sh
cd runtime/shared-coordination
python -B -m unittest -v test_coordination test_transport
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
Before connecting a live App, add explicit provisioning with a pinned server
identity (separate from the database identity), authenticated enrollment,
owner/workspace binding, rate limits, and tests across isolated processes and
transport disconnects. Before any billed work, require a separately approved
sole egress, independent rollback protection, provider-side accounting and
reconciliation. Copying an older snapshot of this same database is not
detected by its identity. Do not run against production data.

The fixture uses a temporary CA, an independently configured TLS leaf
fingerprint, and a separate ledger pin. Bad TLS identity must stop before a
device signs or sends a request. An operator explicitly approves a public
key and validates a one-use device-signed challenge out of band; there are no
remote administrative endpoints. The two test clients keep separate sequence
databases when reconnecting. A client can recover its unstarted lease with a
fresh signed request, but neither client can reclaim an unresolved start.

The fixture binds only 127.0.0.1 and sends no provider calls. Client and
coordinator objects are restarted/reopened in tests; the tests do not use
two Macs or imply a production network deployment. Production storage
permissions, certificate rotation, real owner/workspace enrollment and
live App integration remain gated.

## Swift HTTPS readiness rehearsal

On an isolated macOS runner with the Hub CI dependencies and Python 3.12,
run `swift test --package-path app --filter SharedHubLoopbackTests`.
Each scenario starts its own Python process in a private temporary directory.
The test reads the port, ephemeral root, expected leaf digest, ledger identity
and signing public key from a private file before contacting the server.
This file is a test control channel. It provides no live provisioning mechanism.

The Swift client uses the fixed numeric loopback host, one readiness path and
a fresh ephemeral session. Only a UUID nonce is sent after TLS verification.
A signed proof is scoped to the nonce, ledger and TLS leaf. A verified result
is diagnostic only. It cannot identify another Mac, register a device, acquire
a lease, authorize a dispatch or approve any charge.

The disposable listener exercises the same Python readiness handler and signer
as the coordination tests. The harness rejects all other paths and credentials,
counts POSTs, holds a reply across a session switch, drops a reply and stalls a
partial body. After stopping it verifies the ledger bytes, identity clock and
empty device and task tables. XCTest independently compares the database and
requires pre-HTTP refusal for the wrong root, leaf pin or IP SAN.

The test authority exists only in that process. Do not install it in a trust
store. No real Hub, user session, cloud account or provider is involved.
