# Task artifacts

Pack Hub supports generic binary artifacts tied to a task execution run. This is an internal task-content mechanism, not a public URL or external sharing feature.

## Storage and access

SQLite stores only the artifact’s required metadata: task and room IDs, run ID and fence, per-name revision, SHA-256, MIME type, byte size, uploader, idempotency key, and superseded artifact ID. File bytes live in a separate local content-addressed store under `hub/task-artifacts/<first-two-hash-chars>/<sha256>`. The store uses private directory/file permissions (0700/0600); reads verify both the recorded length and SHA-256. Audit entries contain artifact IDs and sizes, not file bodies or hashes.

Internal access follows Hub’s existing authenticated member-wide read model, like image attachments; this feature does not add a per-task ACL. Upload, list, and read are explicitly denied to external members, and no new external sharing permission is introduced. Only upload outputs appropriate for the existing Hub member audience—never prompts, credentials, or private material that should not be visible to those members. The maximum file size is 25 MiB; each room has a 500 MiB quota over unique content hashes. Identical bytes share one stored blob. There is no delete or retention API because artifact references and versions are immutable.

`hub/backup-db.sh` includes `task-artifacts` beside image attachments in the existing checksum-covered content archive, so the SQLite metadata and its file bytes are backed up together. The existing archive name and verification flow remain compatible with older backups.

## Upload and read

A worker first calls `task_claim`, then `run_start`. The returned `run_id` and monotonic `fence` are required for `task_artifact_put` along with the current `claim_token`:

```json
{
  "task_id": 123,
  "claim_token": "<current claim token>",
  "run_id": 456,
  "fence": 2,
  "filename": "result.bin",
  "mime": "application/octet-stream",
  "data_base64": "<base64 file bytes>",
  "idempotency_key": "attempt-2-result"
}
```

The returned metadata includes `artifact_id`, `sha256`, `revision`, and `supersedes_id`. Use `task_artifact_list` for metadata only and `task_artifact_get` for bytes; get verifies integrity before returning base64 content. Upload names are reduced to a basename, so local paths are never stored as artifact locations.

Reusing an idempotency key with the same name, MIME type, size, and hash returns the original artifact. Reusing it for different content is rejected. A new idempotency key and new content create an immutable version; the previous row is preserved and linked through `supersedes_id`. Physical blobs are deduplicated by SHA-256.

## Envelope references and attempts

A structured completion envelope may reference an uploaded artifact using all five binding fields:

```json
{
  "kind": "file",
  "artifact_id": 789,
  "run_id": 456,
  "fence": 2,
  "revision": 1,
  "sha256": "<64-character SHA-256>"
}
```

At `task_complete`, Hub verifies that the artifact belongs to the task and room, was uploaded by the current holder, and matches the currently running run, fence, revision, and hash. Existing `path` and `url` references remain accepted for backward compatibility, but they are not converted into stored artifacts.

Review rejection does not rewrite or delete prior artifacts. A retry or rewind starts a new run with a higher fence; uploading the same filename creates the next revision rather than overwriting the old one. Transfer closes the old run and invalidates its holder token; the receiver must accept the transfer and start a new run before uploading. Stale holders and stale envelope references are rejected.
