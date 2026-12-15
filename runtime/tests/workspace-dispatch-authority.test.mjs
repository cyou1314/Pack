import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

test("SQLite dispatch ledger: two real workers, fatal boundaries and no provider", () => {
  const script = fileURLToPath(new URL("../dispatch-authority/test_authority.py", import.meta.url));
  const run = spawnSync("python3", ["-B", script], { encoding: "utf8", timeout: 90_000 });
  assert.ifError(run.error);
  assert.equal(run.status, 0, run.stderr);
  const proof = "PASS SQLite dispatch authority: 5/5; independent writers, crash, epoch, escrow; no network";
  assert.equal(run.stdout.trim(), proof);
  console.log(proof);
});
