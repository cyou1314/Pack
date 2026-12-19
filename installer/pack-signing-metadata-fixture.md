# Pack signing metadata rehearsal (synthetic only)

Run `python3 -B -m unittest discover -s installer -p test_pack_signing_metadata.py -v`.
The optional CLI accepts only an explicitly marked, manually scrubbed synthetic JSON fixture.
See the test's `fixture()` for the entire small schema. Do not point it at real signing
dumps, profiles, credentials, certificates, account records, or keys. The fixture date
is a test input, not a source of real signed-profile time validity.

This checks consistency only: intended Bundle ID, signer Team ID, application ID
prefix (which need not be the Team ID), single exact default group on the app,
authorized profile group, non-debug mode, expiry, and a synthetic signer-label match.
A profile may authorize the expected group by exact value or by the expected prefix's
bounded wildcard. The app must claim the exact group; multiple, reordered, shared,
or foreign groups fail closed. This checker never signs, parses or validates a real
provisioning profile, verifies code signature or notarization, touches Keychain, or
runs OAuth. The label is illustrative, not a verified certificate identity.

Before claiming real persistence, verify the actual distribution signature and
authorized embedded provisioning profile on the exact approved bundle, then test
device-only Keychain add/read/refusal, and separately test Google opt-in, re-open,
renewal and sign-out. Keep unsigned/ad-hoc trials session-only.
