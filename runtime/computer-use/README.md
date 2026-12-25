# Pack Computer Use authorization slice

This is a local Runtime authorization boundary with a synthetic MCP regression bridge and Pack's native, local-only owner-review UI. Run the available synthetic tests with:

```sh
node --test runtime/tests/computer-use-authorization.test.mjs runtime/tests/local-owner-approval.test.mjs
```

The macOS app starts a same-user Unix-domain socket at `~/.pack/computer-use-owner.sock`. `runtime/computer-use/local-owner-approval.mjs` exports `openWithPackLocalOwnerUI(...)` and `createPackLocalOwnerApprovalCallback(...)`; the callback transmits the frozen gate preview to that socket and waits for a decision from the native review sheet. The app presents the target, window, run, profile, policy revision, action hash, expiry, and exact action JSON. It returns a decision only for the matching request ID and action hash. Missing UI, malformed replies, disconnects, and expiry fail closed. This interface is separate from Pack's Hub task-approval cards and never calls Hub.

The gate opens only for a profile explicitly carrying `computerUse`, with the local UI callback and a supported dedicated session. Each approval binds run ID, profile ID, policy revision, target identity, window ID, canonical action hash, and action expiry; policy expiry is also checked before and after owner review and again before execution.

An ambiguous execution acknowledgement moves the session to `outcome_uncertain`. The same action is consumed and is never retried. The exclusive lease stays held; Stop, release, transfer, and later actions are blocked until reconciliation returns a definite outcome. Stop is sent only after the Pack-created session record and the backend's ownership proof both identify that exact session.

Prompts, screenshots, OCR/accessibility text, input text, action payloads, and provider output stay out of Hub task cards, collaboration metadata, and audit records. They are shown only in the local owner-review sheet. Hub collaboration tasks remain blocked with `execution_enabled=false`.

`synthetic-open-skydive-mcp.mjs` is an in-memory MCP-shaped test double. Its `pack.synthetic.open_skydive.*` tools and `0.0-test` server identity are harness fixtures, not upstream Open Skydive API claims; it opens no OS desktop session and makes no network calls. The string `pack.computer-use.atomic-revalidation.v1` describes only the contract exercised by this fixture; it does not prove that a real backend revalidates atomically. The gate accepts only this sealed synthetic fixture, not arbitrary backends or caller-supplied guard text. No real desktop backend is connected or enabled. Valen-Team/Open Skydive is retained only as an isolated evaluation candidate, not a production default. The `computerUse` profile capability remains only a marker until a separately trusted adapter's execution-time checks are independently verified.
