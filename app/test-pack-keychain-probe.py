#!/usr/bin/env python3
"""Check a built trial App in hosted CI without opening an existing vault."""
import os
from pathlib import Path
import subprocess
import uuid

FLAG = "--pack-trial-keychain-probe"
PREFIX = "PACK_SYNTHETIC_KEYCHAIN_PROBE="
BLOCKED = {
    "missing-entitlement", "interaction-blocked",
    "authentication-blocked", "keychain-unavailable",
}


def hosted():
    return (
        os.environ.get("GITHUB_ACTIONS") == "true"
        and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
        and os.environ.get("RUNNER_OS") == "macOS"
    )


def run_synthetic_probe(app: Path):
    """The caller already extracted and verified the exact trial artifact."""
    if not hosted():
        print("PACK_SYNTHETIC_KEYCHAIN=NOT_RUN_OUTSIDE_HOSTED_CI", flush=True)
        return
    binary = app / "Contents/MacOS/PackApp"
    if not binary.is_file() or binary.is_symlink():
        raise RuntimeError("verified Pack binary missing")

    env = {key: os.environ[key] for key in ("HOME", "TMPDIR", "GITHUB_ACTIONS",
                                           "RUNNER_ENVIRONMENT", "RUNNER_OS") if key in os.environ}
    env.update(PATH="/usr/bin:/bin", LC_ALL="C", PACK_SYNTHETIC_KEYCHAIN_CI="1")
    nonce = str(uuid.uuid4())

    def call(step):
        # A new process for each stage: no in-memory success can satisfy
        # the reopen check. Never print raw app output or the synthetic UUID.
        try:
            result = subprocess.run([binary, FLAG, step, nonce], env=env, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                    timeout=15, check=False)
        except (subprocess.TimeoutExpired, OSError, UnicodeError):
            raise RuntimeError("synthetic Keychain child did not complete: " + step) from None
        value = result.stdout.strip()
        if result.returncode or not value.startswith(PREFIX) or "\n" in value:
            raise RuntimeError("synthetic Keychain child refused or invalid: " + step)
        return value[len(PREFIX):]

    created = None
    confirmed = False
    try:
        created = call("create")
        if created in BLOCKED:
            # SecItemAdd returned a definite denial. The probe never claims
            # signed-app or logged-in user readiness from this outcome.
            print("PACK_SYNTHETIC_KEYCHAIN=BLOCKED:" + created, flush=True)
            return
        if created != "created":
            raise RuntimeError("unexpected synthetic Keychain create result")
        state = call("check")
        if state != "verified":
            if state in BLOCKED:
                print("PACK_SYNTHETIC_KEYCHAIN=REOPEN_BLOCKED:" + state, flush=True)
            raise RuntimeError("synthetic Keychain value not verified in second process")
        confirmed = True
    finally:
        if created in {"created", None}:
            # A process can die after committing its write but before its
            # receipt. The App deletes only a byte-exact synthetic record for
            # this attempt. Never repair an ACL, reset a keychain or try legacy.
            cleanup = call("remove")
            if cleanup not in {"removed", "absent"} or call("check") != "absent":
                print("PACK_SYNTHETIC_KEYCHAIN=CLEANUP_NOT_CONFIRMED", flush=True)
                raise RuntimeError("synthetic Keychain cleanup not confirmed")
    if confirmed:
        print("PACK_SYNTHETIC_KEYCHAIN=ROUNDTRIP_AND_CLEANUP_VERIFIED", flush=True)
