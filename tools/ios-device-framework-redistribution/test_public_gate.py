# SPDX-License-Identifier: MIT
import json
from pathlib import Path
import plistlib
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import public_gate as gate
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ios-device-framework-build"))
import device_build
from test_qa import sample_image


def map_fixture(archives, *, arch="arm64"):
    rows = ["# Path: /proof/NodeMobile.framework/NodeMobile", f"# Arch: {arch}", "# Object files:",
            "[  0] linker synthesized", "[  1] /proof/NodeMobile.build/Objects-normal/arm64/NodeMobile.o"]
    for i, name in enumerate(archives, 2):
        rows.append(f"[ {i}] /proof/tools/ios-framework/bin/{name}(file.o)")
    return ("\n".join([*rows, "# Sections:", "# Symbols:"]) + "\n").encode()


def macho_with(*names, sign=False, absl=None, marker=b""):
    data = bytearray(sample_image("iphoneos"))
    commands = []
    for lib in names:
        value = lib.encode() + b"\0"
        size = (24 + len(value) + 7) & ~7
        commands.append(struct.pack("<6I", 0xC, size, 24, 0, 0, 0) + value.ljust(size - 24, b"\0"))
    if absl:
        value = absl.encode() + b"\0"
        size = (12 + len(value) + 7) & ~7
        commands.append(struct.pack("<3I", 0x8000001C, size, 12) + value.ljust(size - 12, b"\0"))
    if sign:
        commands.append(struct.pack("<4I", 0x1D, 16, 0, 0))
    count, size = struct.unpack_from("<2I", data, 16)
    all_extra = b"".join(commands)
    data[32+size:32+size] = all_extra
    struct.pack_into("<2I", data, 16, count + len(commands), size + len(all_extra))
    return bytes(data) + marker


class PublicGateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.framework = self.root / "NodeMobile.framework"
        self.framework.mkdir()
        (self.framework / "Headers").mkdir()
        (self.framework / "Headers/NodeMobile.h").write_text("/* synthetic */")
        self.binary = self.framework / "NodeMobile"
        self.binary.write_bytes(macho_with(*gate.DYLIB_REQUIRED))
        self.binary.chmod(0o755)
        self.info = self.framework / "Info.plist"
        self.info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.janeasystems.NodeMobile"}))

    def test_macho_expected_imports_and_shell(self):
        self.assertEqual(gate.verify_framework_tree(self.framework), sorted(gate.DYLIB_REQUIRED))

    def test_unknown_dependency_and_rpath_denied(self):
        for kwargs in ({"names": [*gate.DYLIB_REQUIRED, "@rpath/SomeOther.framework/SomeOther"]},
                       {"names": list(gate.DYLIB_REQUIRED), "absl": "/unreviewed/local"}):
            libs = kwargs.pop("names")
            with self.subTest(kwargs=kwargs):
                self.binary.write_bytes(macho_with(*libs, **kwargs))
                with self.assertRaisesRegex(ValueError, "unreviewed"):
                    gate.verify_framework_tree(self.framework)

    def test_metadata_and_embedded_app_and_dsh_denied(self):
        for flags, needle in (({"sign": True}, "code signature"),
                              ({"marker": b"@deepseek-ai/dsh-connector"}, "application/runtime")):
            with self.subTest(flags=flags):
                self.binary.write_bytes(macho_with(*gate.DYLIB_REQUIRED, **flags))
                with self.assertRaisesRegex(ValueError, needle):
                    gate.verify_framework_tree(self.framework)

    def test_unexpected_framework_path_denied_before_binary(self):
        for name in ("Payload", "Runner.app", "config.json", "NodeMobile.framework.dSYM", "embedded.mobileprovision"):
            path = self.framework / name
            with self.subTest(name=name):
                path.write_text("non-shipping synthetic fixture")
                with patch.object(gate, "verify_binary") as check, self.assertRaisesRegex(ValueError, "clean NodeMobile"):
                    gate.verify_framework_tree(self.framework)
                check.assert_not_called()
                path.unlink()

    def test_link_map_exact_archives_and_not_simulator(self):
        archives = sorted(f"lib{name}.a" for name in gate.ARCHIVE_ROOTS)
        self.assertEqual(set(gate.parse_link_map(map_fixture(archives), archives)), set(archives))
        for data, why in ((map_fixture(archives[:-1]), "actual linked archives"),
                          (map_fixture([*archives, "libunexpected.a"]), "unreviewed archive"),
                          (map_fixture(archives, arch="x86_64"), "not an Xcode device link map"),
                          (map_fixture(archives).replace(b"NodeMobile.o", b"Runner.o"), "unexpected direct")):
            with self.subTest(why=why), self.assertRaisesRegex(ValueError, why):
                gate.parse_link_map(data, archives)

    def test_link_map_must_name_this_build_image_and_recipe_archive_directory(self):
        archives = ["libnode.a"]
        data = map_fixture(archives)
        product = Path("/proof/NodeMobile.framework/NodeMobile")
        directory = Path("/proof/tools/ios-framework/bin")
        self.assertEqual(gate.parse_link_map(data, archives, product, directory), {"libnode.a": 1})
        with self.assertRaisesRegex(ValueError, "different built image"):
            gate.parse_link_map(data, archives, Path("/foreign/NodeMobile.framework/NodeMobile"), directory)
        with self.assertRaisesRegex(ValueError, "outside the frozen source"):
            gate.parse_link_map(data, archives, product, Path("/foreign/tools/ios-framework/bin"))

    def test_independent_review_and_map_hash_required(self):
        data = {"format": gate.REVIEW_FORMAT, "licensesReviewedForActualImage": True,
                "builderReceiptSha256": "a"*64, "actualLinkMapSha256": "b"*64}
        note = self.root / "review.json"
        note.write_text(json.dumps(data))
        with patch.object(gate, "inspect") as inspect, self.assertRaisesRegex(ValueError, "review SHA-256"):
            gate.review(self.root, "a"*64, self.root, self.root/"absent", note, "c"*64)
        inspect.assert_not_called()
        map_path = self.root / "map.txt"
        map_path.write_bytes(map_fixture(["libnode.a"]))
        with patch.object(gate, "inspect") as inspect, self.assertRaisesRegex(ValueError, "review does not match inputs"):
            gate.review(self.root, "a"*64, self.root, map_path, note, gate.digest(note))
        inspect.assert_not_called()

    def test_archive_only_expected_contents_and_atomic_nomutation(self):
        license_file = self.root / "LICENSE"
        license_file.write_text("synthetic")
        report = {"frameworkSha256": gate.tree_hash(self.framework)}
        inventory = {"notices": {"LICENSE": gate.digest(license_file)}}
        out = self.root / "eligible-probe-only.zip"
        gate.emit(out, self.framework, self.root, report, inventory)
        with zipfile.ZipFile(out) as z:
            self.assertEqual(set(z.namelist()), {"NodeMobile.framework/NodeMobile", "NodeMobile.framework/Info.plist",
                             "NodeMobile.framework/Headers/NodeMobile.h", "notices/LICENSE", "source-sbom.json",
                             "redistribution-proof.json"})
        license_file.write_text("changed after review")
        denied = self.root / "denied.zip"
        with self.assertRaisesRegex(ValueError, "source notice changed"):
            gate.emit(denied, self.framework, self.root, report, inventory)
        self.assertFalse(denied.exists())

    def test_public_zip_requires_true_link_source_and_actual_load_graph(self):
        (self.root / "LICENSE").write_text("synthetic")
        inventory = {"notices": {"LICENSE": gate.digest(self.root / "LICENSE")},
                     "archiveSourceRoots": {"libnode.a": "src"}}
        inventory_sha = gate.hash_bytes(gate.canonical(inventory))
        receipt = self.root / "receipt.json"
        receipt.write_text(json.dumps({"build": {"iphoneosSdk": "26.5", "target": "iphoneos-arm64"}}))
        receipt_sha = gate.digest(receipt)
        proof = {"binarySha256": gate.digest(self.binary), "frameworkSha256": gate.tree_hash(self.framework),
                 "minimumOS": "14.0.0", "iphoneosSdk": "26.0.0"}
        link_proof = {"check": "unsigned-link-only", "ready": False, "binarySha256": proof["binarySha256"],
                      "probeSha256": "9" * 64}
        map_file = self.root / "linkmap.txt"
        image = Path("/proof/NodeMobile.framework/NodeMobile")
        map_file.write_bytes(map_fixture(["libnode.a"]))
        original = self.root / "tools/ios-framework/NodeMobile"
        original.mkdir(parents=True)
        (original / "NodeMobile.h").write_bytes((self.framework / "Headers/NodeMobile.h").read_bytes())
        (original / "Info.plist").write_bytes(plistlib.dumps({}))
        header_sha = gate.digest(original / "NodeMobile.h")
        with patch.object(gate, "inspect", return_value=proof), patch.object(gate, "FROZEN_NOTICE_INVENTORY", inventory_sha), \
             patch.object(gate, "HEADER_SHA", header_sha):
            for extra, expected in (({"check": "unsigned-uikit-sdk-only"}, "verified _node_start"),
                                    ({"binarySha256": "f" * 64}, "verified _node_start"), ({}, "outside the frozen source")):
                out = self.root / "absent.zip"
                with self.assertRaisesRegex(ValueError, expected):
                    gate.package_hosted(out, self.root, self.root, image, map_file, receipt_sha,
                                        {**link_proof, **extra}, inventory)
                self.assertFalse(out.exists())
            map_file.write_bytes(map_fixture(["libnode.a"]).replace(b"/proof/tools/ios-framework/bin/",
                                 str(self.root / "tools/ios-framework/bin").encode() + b"/"))
            out = self.root / "synthetic-approved-only-test.zip"
            result = gate.package_hosted(out, self.root, self.root, image, map_file, receipt_sha, link_proof, inventory)
            self.assertEqual(gate.digest(out), result["publicZipSha256"])
            self.assertIs(result["ready"], False)
            self.assertEqual(result["imageRuntime"], {"platform": "iphoneos", "architecture": "arm64", "minimumOS": "14.0.0",
                                                     "sdk": "26.0.0"})

    def test_actual_xcode_show_settings_must_confirm_link_map_and_unsigned(self):
        def valid(*args, **kwargs):
            self.assertIn("-showBuildSettings", args)
            self.assertIn("CODE_SIGNING_ALLOWED=NO", args)
            self.assertTrue(kwargs["env"]["XCODE_XCCONFIG_FILE"].endswith("device-audit.xcconfig"))
            return f" LD_GENERATE_MAP_FILE = YES\n LD_MAP_FILE_PATH = {self.root}/NodeMobile-link-map.txt\n CODE_SIGNING_ALLOWED = NO"
        with patch.object(device_build, "tool", side_effect=valid):
            self.assertEqual(device_build.prepare_xcode_map(self.root, self.root, {}), self.root/"NodeMobile-link-map.txt")
        with patch.object(device_build, "tool", return_value="LD_GENERATE_MAP_FILE = NO"):
            with self.assertRaisesRegex(ValueError, "actual Xcode settings"):
                device_build.prepare_xcode_map(self.root, self.root, {})


if __name__ == "__main__":
    unittest.main()
