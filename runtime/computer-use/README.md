# Pack Computer Use authorization slice

This is a local Runtime authorization boundary with a synthetic MCP regression bridge. Run it with:

```sh
node --test runtime/tests/computer-use-authorization.test.mjs
```

The gate opens only for a profile explicitly carrying `computerUse`, when a `requestLocalOwnerApproval` callback is supplied, and for that profile's dedicated session. The callback receives a frozen preview of the exact action and binding; the caller cannot approve by passing `{ approved: true }` or alter the bound request. The callback must return `true` only after the local owner reviews and approves that preview. No callback means the path is unavailable. Each approval binds run ID, profile ID, policy revision, target identity, window ID, canonical action hash, and action expiry; the policy has its own expiry. The gate checks policy and expiry before and after the owner-review callback and again before execution.

An ambiguous execution acknowledgement moves the session to `outcome_uncertain`. The same action is consumed and is never retried. The exclusive lease stays held; Stop, release, transfer, and later actions are blocked until reconciliation returns a definite outcome. Stop is sent only after the Pack-created session record and the backend's ownership proof both identify that exact session.

The preview is intended for a local owner UI. Prompts, screenshots, OCR/accessibility text, input text, action payloads, and provider output must stay out of Hub task cards, collaboration metadata, and audit records. This slice has no Hub import or Hub endpoint.

`synthetic-open-skydive-mcp.mjs` is an in-memory MCP-shaped test double. Its `pack.synthetic.open_skydive.*` tools and `0.0-test` server identity are harness fixtures, not upstream Open Skydive API claims; it opens no OS desktop session and makes no network calls. The string `pack.computer-use.atomic-revalidation.v1` describes the contract exercised by this fixture, but a self-declared string or method set cannot prove that a real backend revalidates atomically. The gate therefore accepts only the sealed in-memory fixture, not arbitrary backends. No production Computer Use backend or owner UI is wired here; the `computerUse` profile capability remains only a marker, and Hub collaboration placeholders remain execution-disabled. Production writes remain unavailable until a separately trusted adapter and local owner UI are integrated and the adapter's execution-time checks are independently verified.
