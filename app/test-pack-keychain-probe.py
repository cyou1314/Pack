#!/usr/bin/env python3
"""Measure Keychain behavior in a separate, matching-signature hosted lab fixture."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import uuid

FLAG = "--pack-trial-keychain-probe"
PREFIX = "PACK_SYNTHETIC_KEYCHAIN_PROBE="
BLOCKED = {
    "missing-entitlement", "interaction-blocked",
    "authentication-blocked", "keychain-unavailable",
}
RESULTS = BLOCKED | {"created", "verified", "removed", "absent", "occupied", "mismatch", "unexpected"}


def hosted():
    return (
        os.environ.get("GITHUB_ACTIONS") == "true"
        and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
        and os.environ.get("RUNNER_OS") == "macOS"
    )


def signature_profile(bundle):
    inspect = subprocess.run(["/usr/bin/codesign", "--display", "--verbose=4", bundle],
                             capture_output=True, check=True, timeout=10)
    metadata = set(inspect.stderr.decode("utf-8").splitlines())
    identifier = "Identifier=com.cyou.pack.trial"
    if not {identifier, "Signature=adhoc", "TeamIdentifier=not set"}.issubset(metadata):
        return None
    inspect = subprocess.run(["/usr/bin/codesign", "--display", "--entitlements", ":-", bundle],
                             capture_output=True, check=True, timeout=10)
    if inspect.stdout.strip() and plistlib.loads(inspect.stdout):
        return None
    return ("com.cyou.pack.trial", "adhoc", "no-team", "no-entitlements")


def run_synthetic_probe(app: Path):
    """The caller already extracted and verified the exact trial artifact."""
    if not hosted():
        print("PACK_SYNTHETIC_KEYCHAIN=NOT_RUN_OUTSIDE_HOSTED_CI", flush=True)
        return
    shipped = app / "Contents/MacOS/PackApp"
    if not shipped.is_file() or shipped.is_symlink():
        raise RuntimeError("verified Pack binary missing")
    # Pin known diagnostics flags/namespace out of the delivered executable.
    # The executable target does not contain the separately compiled source.
    data = shipped.read_bytes()
    if any(value in data for value in (FLAG.encode(), PREFIX.encode(), b"ci-only-keychain-probe")):
        raise RuntimeError("synthetic probe was included in the delivered trial App")
    print("PACK_DELIVERED_PROBE_ENTRY=ABSENT", flush=True)
    profile = signature_profile(app)
    if profile is None:
        print("PACK_SYNTHETIC_KEYCHAIN=NOT_COMPARABLE_SIGNING_PROFILE", flush=True)
        return
    with tempfile.TemporaryDirectory(prefix="pack-keychain-lab-", dir=app.parent) as folder:
        probe = Path(folder) / "PackKeychainLab.app"
        binary = probe / "Contents/MacOS/PackApp"
        binary.parent.mkdir(parents=True, mode=0o700)
        shutil.copyfile(app / "Contents/Info.plist", probe / "Contents/Info.plist")
        fixture = Path(__file__).with_name("ProbeFixtures") / "SyntheticKeychainProbe.swift"
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-O", "-parse-as-library", fixture, "-o", binary],
                       check=True, timeout=90)
        # Sign only the temporary throwaway fixture with the candidate's
        # existing ad-hoc, no-entitlement class. Do not resign the artifact.
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", probe], check=True, timeout=20)
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", probe], check=True, timeout=20)
        if signature_profile(probe) != profile:
            raise RuntimeError("synthetic probe and delivered app have different signing profiles")
        print("PACK_SYNTHETIC_KEYCHAIN_SIGNER=ANALOGOUS_ADHOC_NO_ENTITLEMENTS", flush=True)
        run_isolated(binary)


def run_isolated(binary):
    env = {key: os.environ[key] for key in ("HOME", "TMPDIR", "GITHUB_ACTIONS",
                                           "RUNNER_ENVIRONMENT", "RUNNER_OS") if key in os.environ}
    env.update(PATH="/usr/bin:/bin", LC_ALL="C", PACK_SYNTHETIC_KEYCHAIN_CI="1")
    selftest = subprocess.run([binary, "--synthetic-probe-self-test"], env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=15, check=False)
    if selftest.returncode or selftest.stdout.strip() != "PACK_SYNTHETIC_KEYCHAIN_SELFTEST=VERIFIED":
        raise RuntimeError("isolated synthetic-only probe self-test did not pass")
    print("PACK_SYNTHETIC_KEYCHAIN_SELFTEST=VERIFIED", flush=True)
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
        status = value[len(PREFIX):] if value.startswith(PREFIX) else ""
        if result.returncode or status not in RESULTS or "\n" in value:
            raise RuntimeError("synthetic Keychain child refused or invalid: " + step)
        return status

    created = None
    confirmed = False
    try:
        created = call("create")
        if created in BLOCKED:
            # SecItemAdd returned a definite denial. The probe never claims
            # signed-app or logged-in user readiness from this outcome.
            print("PACK_SYNTHETIC_KEYCHAIN=ANALOGOUS_BLOCKED:" + created, flush=True)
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
        print("PACK_SYNTHETIC_KEYCHAIN=ANALOGOUS_ROUNDTRIP_AND_CLEANUP_VERIFIED", flush=True)
