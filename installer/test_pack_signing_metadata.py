import contextlib
import copy
import io
import json
import tempfile
import unittest
from pathlib import Path

import check_pack_signing_metadata as tool


def fixture():
    team, prefix, bundle = "TESTTEAM01", "FIXPREFIX1", "invalid.example.pack"
    group = prefix + "." + bundle
    return {
        "schema": "pack-synthetic-signing-v1", "synthetic": True, "as_of": "2030-01-01",
        "expected": {"bundle_id": bundle, "team_id": team, "app_prefix": prefix, "default_group": group},
        "app": {"bundle_id": bundle, "team_id": team, "app_id": group, "groups": [group],
                "debug": False, "signer_class": "developer-id-application",
                "signer_label": "fixture-signer-first"},
        "profile": {"team_id": team, "kind": "developer-id", "app_id": group,
                    "allowed_groups": [group], "debug": False, "expires": "2031-01-01",
                    "signer_labels": ["fixture-signer-first", "fixture-signer-second"]},
    }


class MetadataTests(unittest.TestCase):
    def test_explicit_profile_group(self):
        self.assertEqual(tool.check(fixture()), tool.PASS)

    def test_profile_prefix_wildcard_not_runtime_group(self):
        item = fixture()
        item["profile"]["allowed_groups"] = ["FIXPREFIX1.*"]
        self.assertEqual(tool.check(item), tool.PASS)
        item["app"]["groups"] = ["FIXPREFIX1.*"]
        with self.assertRaisesRegex(tool.Refused, "WRONG_DEFAULT_GROUP"):
            tool.check(item)

    def test_bad_records_refused(self):
        mutations = [
            ("expected", "bundle_id", "com.cyou.pack.trial", "TRIAL_BUNDLE"),
            ("expected", "default_group", "TESTTEAM01.invalid.example.pack", "OUTSIDE_PREFIX"),
            ("app", "bundle_id", "invalid.example.other", "BUNDLE_OR_TEAM"),
            ("app", "team_id", "OTHERTEAM1", "BUNDLE_OR_TEAM"),
            ("app", "app_id", "TESTTEAM01.invalid.example.pack", "APP_ID_MISMATCH"),
            ("app", "groups", ["FIXPREFIX1.invalid.example.other"], "WRONG_DEFAULT_GROUP"),
            ("app", "groups", ["FIXPREFIX1.invalid.example.other", "FIXPREFIX1.invalid.example.pack"], "INVALID_LIST"),
            ("app", "groups", ["FIXPREFIX1.invalid.example.pack", "FIXPREFIX1.invalid.example.other"], "INVALID_LIST"),
            ("app", "groups", [], "INVALID_LIST"),
            ("app", "signer_class", "ad-hoc", "WRONG_SIGNER_CLASS"),
            ("app", "signer_label", "fixture-signer-unknown", "SIGNER_LABEL_NOT_AUTHORIZED"),
            ("app", "debug", True, "DEBUG_NOT_DISABLED"),
            ("app", "debug", 0, "DEBUG_NOT_DISABLED"),
            ("profile", "debug", True, "DEBUG_NOT_DISABLED"),
            ("profile", "kind", "app-store", "WRONG_SIGNER_CLASS"),
            ("profile", "team_id", "OTHERTEAM1", "BUNDLE_OR_TEAM"),
            ("profile", "app_id", "FIXPREFIX1.*", "APP_ID_MISMATCH"),
            ("profile", "expires", "2030-01-01", "PROFILE_NOT_VALID"),
            ("profile", "expires", "2030-02-30", "INVALID_DATE"),
            ("profile", "allowed_groups", [], "INVALID_LIST"),
            ("profile", "allowed_groups", ["OTHERTEAM1.*"], "OUT_OF_SCOPE"),
            ("profile", "allowed_groups", ["FIXPREFIX1.*", "FIXPREFIX1.invalid.example.other"], "OUT_OF_SCOPE"),
            ("profile", "signer_labels", ["fixture-signer-second"], "SIGNER_LABEL_NOT_AUTHORIZED"),
        ]
        for section, field, value, err in mutations:
            with self.subTest(section=section, field=field, value=value):
                item = fixture()
                item[section][field] = value
                with self.assertRaisesRegex(tool.Refused, err):
                    tool.check(item)

    def test_missing_extra_and_not_synthetic(self):
        item = fixture()
        del item["profile"]["debug"]
        with self.assertRaisesRegex(tool.Refused, "UNEXPECTED_FIELDS"):
            tool.check(item)
        item = fixture()
        item["private_material"] = "fixture-marker-not-secret"
        with self.assertRaisesRegex(tool.Refused, "UNEXPECTED_FIELDS"):
            tool.check(item)
        item = fixture()
        item["synthetic"] = 1
        with self.assertRaisesRegex(tool.Refused, "SYNTHETIC_INPUT_REQUIRED"):
            tool.check(item)

    def test_bounded_and_strict_json(self):
        items = [(b" " * (tool.MAX_BYTES + 1), "INPUT_TOO_LARGE"),
                 (b'{"schema":0,"schema":1}', "DUPLICATE_FIELD"),
                 (b'{"profile":{"kind":0,"kind":1}}', "DUPLICATE_FIELD"),
                 (b"\xff", "INVALID_JSON"), (b"[", "INVALID_JSON")]
        for blob, reason in items:
            with self.subTest(reason=reason), self.assertRaisesRegex(tool.Refused, reason):
                tool.parse(blob)

    def test_cli_verbose_for_success_but_never_echoes_input(self):
        with tempfile.TemporaryDirectory() as directory:
            p = Path(directory) / "fixture.json"
            p.write_text(json.dumps(fixture()))
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                self.assertEqual(tool.main([str(p)]), 0)
            self.assertIn("UNVERIFIED actual_signature profile_authenticity notarization keychain oauth persistence",
                          out.getvalue())
            self.assertNotIn("TESTTEAM01", out.getvalue())
            self.assertEqual(err.getvalue(), "")
            malformed = copy.deepcopy(fixture())
            malformed["app"]["extraneous-fixture-marker"] = "should-not-appear"
            p.write_text(json.dumps(malformed))
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                self.assertEqual(tool.main([str(p)]), 1)
            self.assertEqual(out.getvalue(), "")
            self.assertEqual(err.getvalue(), "SYNTHETIC_METADATA_REFUSED UNEXPECTED_FIELDS\n")
            symlink = p.with_name("linked.json")
            symlink.symlink_to(p)
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(tool.main([str(symlink)]), 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
