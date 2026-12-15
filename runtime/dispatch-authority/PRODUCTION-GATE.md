# Paid cross-Mac work: closed

This is a refusal policy, not an exactly-once service. No production
coordinator is selected. Keep the app and Hub paired. Follow the authority
and race fixtures in [STAGING.md](STAGING.md) only as offline evidence.

## What is enforced

- Backup-restored unfinished long tasks retain their existing dispatch block.
  No change here migrates historical files of unknown origin.
- For Mac team handoff, the sender is warned before stopping the original
  batch. The receiver can review progress and select non-API queue members.
  This makes no pricing guarantee about other members or services.
- The picker excludes official API primary, standby and reviewer. The app
  handler rejects workers on transfer. Hub rejects API handoff before
  replay; omitting approvals cannot select API members via the lane planner.
  The durable origin row also denies opening, renewing, claiming, accepting
  or consuming a stale API position, independent of its memory text.
- Before reserving or sending, the worker needs both an explicit empty
  handoff field and a matching local slot from the authenticated Hub context
  for this operation, room, task and member. No slot is a stop, not a quota
  event. An older Hub without that field must be upgraded; check task history
  before proceeding. The slot is not a portable credential. Hub run-start
  still consumes it inside the local transaction before any provider call.
- Fresh local API work and same-Hub quota standby remain subject to the
  existing approval, price, ledger and run-start checks. A separately typed
  new request is new work, not content-level deduplication. This policy
  does not undo prior sends, protect unpatched peers or make a user-run
  local Hub a trusted cross-device payment gateway.

## Prerequisites for lifting the block

1. Choose and separately authorize a trusted sole egress for each provider.
   It must own the credential and actual outbound request. An advisory
   client token, Drive file, presence, backup, lease or restored database
   is not a payment authority. Reject missing proof or any alternate route.
2. Authenticate membership and current device/session revocation. Pin issuer,
   subject, vault, workspace and immutable original batch/step identity
   across transfer, replay, rollback and reinstall. Bind the reviewed payload
   digest, provider, model, account, currency, rate and limit. Reject any
   mismatch; never re-key failed work under a new attempt UUID.
3. Serialize a unique origin, non-rollback fencing epoch and spend reservation
   in durable shared storage. Revalidate the owner at the sole egress. Commit
   a possibly-submitted state before sending. Fail closed during partitions;
   expiry, cancellation and replacement owners cannot reset uncertainty.
4. Keep the reservation on timeout, crash or an unverified receipt. Poll
   or download only a matching confirmed provider operation; reconcile with
   authoritative evidence before settlement. No automatic second create.
   A reliable exactly-once claim would require independently verified
   provider-side idempotency and recovery semantics as well.
5. Before any real use, require independent tests of competing clients,
   revocation and stale epochs, crash on both sides of egress, malformed
   accounting, account swaps and replay after restore, plus separate owner
   approval for external credentials, deployment and any billed validation.
