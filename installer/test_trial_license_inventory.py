#!/usr/bin/env python3
"""Synthetic failures and static checks for an inventory made from pinned inputs."""
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import trial_license_inventory as lic


def archive(files):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as bundle:
        for name, raw in files.items():
            bundle.writestr(name, raw)
    return data.getvalue()


NAME = "test_pkg-1-py3-none-any.whl"
INFO = "test_pkg-1.dist-info/"
META = ("Name: Test-Pkg\nVersion: 1\nMetadata-Version: 2.4\n"
        "Home-page: file:///Users/private/build\nLicense-Expression: MIT\n"
        "License-File: LICENSE\nLicense-File: vendor/NOTICE\n")
FILES = {INFO + "METADATA": META, INFO + "licenses/LICENSE": "MIT\n",
         INFO + "licenses/vendor/NOTICE": "Notice\n"}


def metadata():
    return {"python_version": "3.12.16", "target_triple": "aarch64-apple-darwin",
            "build_options": "pgo+lto", "python_implementation_name": "cpython",
            "python_config_vars": {"PATH": "/Users/private/build"},
            "licenses": ["Python-2.0"], "license_path": "licenses/LICENSE.cpython.txt",
            "build_info": {"extensions": {"_ssl": [{"links": [{"name": "ssl"}],
                                                     "licenses": ["Apache-2.0"],
                                                     "license_paths": ["licenses/LICENSE.ssl.txt"]}]}}}


class Synthetic(unittest.TestCase):
    def test_notice_bytes_and_private_fields(self):
        texts = {}
        item = lic.wheel(NAME, archive(FILES), texts)
        self.assertEqual(item["unverified"], [])
        self.assertEqual(texts[lic.sha(b"Notice\n")], b"Notice\n")
        self.assertNotIn("/Users", json.dumps(item))

    def test_missing_or_empty_declared_file(self):
        files = dict(FILES)
        del files[INFO + "licenses/vendor/NOTICE"]
        files[INFO + "licenses/NOTICE"] = "unrelated"
        files[INFO + "licenses/LICENSE"] = " "
        item = lic.wheel(NAME, archive(files), {})
        self.assertIn("missing:" + INFO + "licenses/vendor/NOTICE", item["unverified"])
        self.assertIn("empty:" + INFO + "licenses/LICENSE", item["unverified"])

    def test_author_list_alone_is_not_a_license(self):
        meta = META.split("License-File:")[0]
        item = lic.wheel(NAME, archive({INFO + "METADATA": meta, INFO + "AUTHORS": "Team"}), {})
        self.assertIn("only_supplementary_notices", item["unverified"])

    def test_legacy_path_and_private_license_value(self):
        meta = ("Name: test_pkg\nVersion: 1\nMetadata-Version: 2.1\n"
                "License: /Users/private/build\nLicense-File: LICENSE\n")
        item = lic.wheel(NAME, archive({INFO + "METADATA": meta, INFO + "LICENSE": "text"}), {})
        self.assertEqual(item["declared_files"], [INFO + "LICENSE"])
        self.assertIn("inspect_freeform_License", item["unverified"])
        self.assertNotIn("/Users", json.dumps(item))

    def test_unsafe_declaration_or_identity(self):
        for bad in ("License-File: ../LICENSE", "License-File: /tmp/build",
                    "Name: shadow", "Version: 2"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                lic.wheel(NAME, archive({**FILES, INFO + "METADATA": META + bad + "\n"}), {})

    def test_ambiguous_member(self):
        with self.assertRaises(ValueError):
            lic.wheel(NAME, archive({**FILES, INFO + "metadata": META}), {})

    def test_wrong_count(self):
        with self.assertRaisesRegex(ValueError, "lock size"):
            lic.wheels(b"test-pkg==1\n", archive({NAME: archive(FILES)}), {})

    @patch.object(lic, "WHEEL_COUNT", 2)
    def test_duplicate_normalized_name(self):
        raw = archive(FILES)
        bundle = archive({NAME: raw, NAME.replace("py3", "py2"): raw})
        with self.assertRaisesRegex(ValueError, "duplicate wheel"):
            lic.wheels(b"Test_Pkg==1\nother==2\n", bundle, {})
        with self.assertRaisesRegex(ValueError, "duplicate lock"):
            lic.wheels(b"Test_Pkg==1\ntest-pkg==1\n", bundle, {})

    def test_mismatched_version(self):
        with patch.object(lic, "WHEEL_COUNT", 1), self.assertRaisesRegex(ValueError, "unmatched"):
            lic.wheels(b"Test_Pkg==2\n", archive({NAME: archive(FILES)}), {})

    def test_bad_archive_digest_and_output_collision(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "file"
            src.write_bytes(b"damaged")
            dest = Path(tmp) / "out"
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                lic.collect(src, src, src, dest)
            self.assertFalse(dest.exists())
            with self.assertRaisesRegex(ValueError, "already exists"):
                lic.collect(src, src, src, src)
            self.assertEqual(src.read_bytes(), b"damaged")

    def test_wrong_target_and_wrong_payload(self):
        installed = {"bin/python3.12": "hash"}
        with self.assertRaisesRegex(ValueError, "metadata"):
            lic.runtime_info(json.dumps({**metadata(), "target_triple": "x86_64-apple-darwin"}),
                             installed, installed, {})
        with self.assertRaisesRegex(ValueError, "payload"):
            lic.runtime_info(json.dumps(metadata()), installed, {"bin/python3.12": "other"}, {})

    def test_missing_extension_text_and_filtered_config(self):
        installed = {"bin/python3.12": "hash"}
        item, _ = lic.runtime_info(json.dumps(metadata()).encode(), installed, installed,
                                   {"licenses/LICENSE.cpython.txt": b"test"})
        self.assertFalse(item["python"]["unverified"])
        self.assertEqual(item["linked_library_declarations"][0]["unverified"],
                         ["missing:licenses/LICENSE.ssl.txt"])
        self.assertNotIn("/Users", json.dumps(item))


def inspect(root):
    raw = (root / "inventory.json").read_bytes()
    report = json.loads(raw)
    runtime = report["runtime"]
    wheels = report["hub"]["wheels"]
    assert len({x["name"] for x in wheels}) == len(wheels) == 62
    assert report["distribution_approved"] is False and report["review"] == "required"
    assert all(value not in raw for value in (b"/Users/", b"/home/", b"python_config_vars",
                                               b"/private/", str(root.resolve()).encode()))
    seen = set()
    for section in [*wheels, runtime["full"], runtime["install_only"], *runtime["embedded_wheels"]]:
        for item in section["files"]:
            text = (root / "notices" / (item["sha256"] + ".txt")).read_bytes()
            assert len(text) == item["bytes"] and lic.sha(text) == item["sha256"]
            seen.add(item["sha256"])
    assert seen == {p.stem for p in (root / "notices").iterdir()}
    assert report["unverified"] == lic.gaps(report["hub"], runtime)
    assert {"component": "hub/fastmcp-slim", "issues": ["no_notice_text"]} in report["unverified"]
    assert sum(bool(w["files"]) for w in wheels) == 61
    assert runtime["matched_payload_members"] == 1762
    assert len(runtime["embedded_wheels"]) == 1
    assert len(runtime["linked_library_declarations"]) == 15
    assert not runtime["python"]["unverified"] and not runtime["full"]["unverified"]
    print("WHEEL_TEXT_COUNT", sum(bool(w["files"]) for w in wheels), "of", len(wheels))
    for w in wheels + runtime["embedded_wheels"]:
        if w["unverified"]:
            print("WHEEL_REVIEW", w["wheel"], w["sha256"], w["labels"], w["unverified"])
    for key in ("python", "install_only", "full"):
        print("RUNTIME_REVIEW", key, len(runtime[key].get("files", [])), runtime[key]["unverified"])
    declarations = runtime["linked_library_declarations"]
    for item in declarations:
        print("EXTENSION", item["module"], item["libraries"], item["license_ids"], item["unverified"])
    print("RUNTIME_MATCH", runtime["matched_payload_members"], "embedded_wheels",
          len(runtime["embedded_wheels"]), "extension_declarations", len(declarations))
    print("INVENTORY_CHECK_PASS: evidence only, distribution not approved")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--inspect":
        inspect(Path(sys.argv[2]))
    else:
        unittest.main(verbosity=2)
