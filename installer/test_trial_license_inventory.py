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


EXPECTED = json.loads((Path(__file__).resolve().parent /
                       "license_sources/fastmcp-slim-4.1.8/expected-source.json").read_bytes())
SLIM = {"name": "fastmcp-slim", "version": "4.1.8", "wheel": EXPECTED["wheel"],
        "sha256": EXPECTED["wheel_sha256"], "labels": {"License-Expression": "Apache-2.0"},
        "files": [], "declared_files": [], "unverified": ["no_notice_text"]}


class Supplement(unittest.TestCase):
    def test_fixed_receipt_and_no_input_mutation(self):
        before = json.dumps(SLIM, sort_keys=True)
        first = lic.slim.supplement([SLIM])
        self.assertEqual(first, lic.slim.supplement([SLIM]))
        self.assertEqual(first[0], EXPECTED)
        self.assertEqual(lic.sha(first[1]), EXPECTED["sha256"])
        self.assertEqual(json.dumps(SLIM, sort_keys=True), before)

    def test_only_the_exact_missing_wheel(self):
        for key, value in (("name", "fastmcp"), ("version", "4.1.9"), ("sha256", "1" * 64),
                           ("wheel", "fastmcp-4.1.8-py3-none-any.whl"),
                           ("labels", {"License-Expression": "MIT"}), ("files", ["LICENSE"]),
                           ("declared_files", ["NOTICE"]), ("unverified", [])):
            with self.subTest(key=key), self.assertRaises(ValueError):
                lic.slim.supplement([{**SLIM, key: value}])
        for entries in ([], [SLIM, SLIM]):
            with self.assertRaises(ValueError):
                lic.slim.supplement(entries)

    def test_changed_or_missing_license_leaves_no_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            copy = Path(tmp) / "LICENSE"
            out = Path(tmp) / "out"
            hub = {"wheels": [SLIM]}
            with patch.object(lic.slim, "COPY", copy), patch.object(lic, "original", return_value=hub), \
                    patch.object(lic, "runtime", return_value={}):
                for data in (None, b"", b"substituted text"):
                    if data is not None:
                        copy.write_bytes(data)
                    with self.assertRaises(ValueError):
                        lic.collect(None, None, None, out)
                    self.assertFalse(out.exists())

    def test_pypi_identity(self):
        asset = {"filename": EXPECTED["wheel"], "packagetype": "bdist_wheel",
                 "digests": {"sha256": EXPECTED["wheel_sha256"]}}
        pkg = {"name": "fastmcp-slim", "version": "4.1.8"}
        lic.slim.check_index({"info": pkg, "urls": [asset]})
        for files in ([], [asset, asset], [{**asset, "digests": {"sha256": "0" * 64}}]):
            with self.assertRaises(ValueError):
                lic.slim.check_index({"info": pkg, "urls": files})

    @patch.object(lic.slim, "COUNT", 3)
    def test_tag_tree_and_notice_mismatch(self):
        tag = {"ref": "refs/tags/v4.1.8", "object": {"type": "commit", "sha": EXPECTED["commit"]}}
        commit = {"sha": EXPECTED["commit"], "tree": {"sha": EXPECTED["tree"]}}
        nodes = [{"path": name, "mode": "100644", "type": "blob", "sha": oid}
                 for name, oid in lic.slim.BLOBS.items()]
        listing = {"sha": EXPECTED["tree"], "truncated": False, "tree": [*nodes, {
            "path": "README.md", "type": "blob"}]}
        lic.slim.check_tree(tag, commit, listing)
        with self.assertRaisesRegex(ValueError, "tag mismatch"):
            lic.slim.check_tree({**tag, "object": {"type": "commit", "sha": "0" * 40}}, commit, listing)
        for change in ({"truncated": True}, {"sha": "1" * 40}, {"tree": nodes},
                       {"tree": [*nodes, {"path": "fastmcp_slim/Notice.md", "type": "blob"}]},
                       {"tree": [*nodes, {"path": "vendor", "type": "commit"}]},
                       {"tree": [{**nodes[0], "sha": "0" * 40}, *listing["tree"][1:]]}):
            with self.assertRaises(ValueError):
                lic.slim.check_tree(tag, commit, {**listing, **change})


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
    assert report["supplements"] == [EXPECTED]
    assert "transitive and vendored code" in report["manual_review"]
    record, upstream = lic.slim.supplement(wheels)
    assert (root / record["path"]).read_bytes() == upstream
    print("SUPPLEMENT_PASS: exact source bytes separate, wheel remains missing embedded text")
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
