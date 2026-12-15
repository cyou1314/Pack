import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

test("shared staging egress accepts only a bound attempt, never a grant or settlement", () => {
  const script = fileURLToPath(new URL("../dispatch-authority/test_staging.py", import.meta.url));
  const run = spawnSync("python3", ["-I", "-B", script], { encoding: "utf8", timeout: 60_000 });
  assert.ifError(run.error);
  assert.equal(run.status, 0, run.stderr);
  const proof = "PASS staging gateway: 3/3; two workers, one possible attempt; client cannot settle";
  assert.equal(run.stdout.trim(), proof);
  console.log(proof);
});
