# SPDX-FileCopyrightText: 2026 moduqishi
# SPDX-License-Identifier: MIT
"""Fast, offline checks. Synthetic reports/Mach-O headers are not platform validation."""
import io
import os
from pathlib import Path
import struct
import tarfile
import tempfile
import unittest
from unittest.mock import call, patch

import apple
import prepare
from prepare import PIN
import verify


class Inputs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)

    def test_exact_dependency_closure(self):
        modules = list(prepare.dsh_packages())
        self.assertEqual(len(modules), 25)
        self.assertEqual(next(e["version"] for name, e, *_ in modules if name == "@deepseek-ai/dsh"), PIN["dsh"])
        self.assertFalse(any("linux" in entry[0] or "android" in entry[0] for entry in modules))

    def test_drifted_registry_lock(self):
        with patch.dict(PIN, dshLockSha256="0" * 64):
            self.assertRaisesRegex(ValueError, "DSH npm pin", list, prepare.dsh_packages())

    def test_malformed_package_name(self):
        with patch.dict(PIN, packages=["../not-allowed"]):
            self.assertRaisesRegex(ValueError, "invalid package", list, prepare.dsh_packages())

    def test_corrupt_cache_fails_before_download(self):
        (self.base / "asset").write_bytes(b"wrong")
        with patch("urllib.request.build_opener") as network:
            self.assertRaisesRegex(ValueError, "digest mismatch", prepare.acquire,
                                   self.base, "asset", "", "0" * 64, fetch=True)
            network.assert_not_called()

    def test_partial_output_never_replaces_existing(self):
        out = self.base / "output"
        with patch("urllib.request.build_opener") as network:
            self.assertRaisesRegex(ValueError, "offline cache", prepare.prepare, "fixture", self.base, out)
            network.assert_not_called()
        self.assertFalse(out.exists())
        out.mkdir()
        sentinel = out / "keep"
        sentinel.write_text("unchanged")
        self.assertRaisesRegex(ValueError, "already exists", prepare.prepare, "fixture", self.base, out)
        self.assertEqual(sentinel.read_text(), "unchanged")

    def test_archive_guards(self):
        for names, kind, reason in [
            (["../outside"], tarfile.REGTYPE, "unsafe"),
            (["package/../outside"], tarfile.REGTYPE, "unsafe"),
            (["/package/absolute"], tarfile.REGTYPE, "unsafe"),
            (["package/file"], tarfile.SYMTYPE, "non-regular"),
            (["package/file"], tarfile.LNKTYPE, "non-regular"),
            (["package/large"], tarfile.REGTYPE, "exceeds"),
            (["package/x", "package/x"], tarfile.REGTYPE, "exists"),
        ]:
            with self.subTest(reason=reason), tempfile.TemporaryDirectory(dir=self.base) as tmp:
                archive = Path(tmp) / "asset"
                with tarfile.open(archive, "w:gz") as out:
                    for name in names:
                        member = tarfile.TarInfo(name)
                        member.type = kind
                        member.size = 1 if kind == tarfile.REGTYPE else 0
                        out.addfile(member, io.BytesIO(b"x"))
                error = FileExistsError if reason == "exists" else ValueError
                with self.assertRaisesRegex(error, reason):
                    prepare.unpack(archive, Path(tmp) / "out", "package", 0 if reason == "exceeds" else 32)
                self.assertFalse((Path(tmp) / "outside").exists())

    def test_hash_covers_mode_path_and_contents(self):
        p = self.base / "asset"
        p.write_bytes(b"abc")
        p.chmod(0o644)
        original = prepare.tree_hash(self.base)
        p.chmod(0o755)
        self.assertNotEqual(prepare.tree_hash(self.base), original)
        p.chmod(0o644)
        p.write_bytes(b"abd")
        self.assertNotEqual(prepare.tree_hash(self.base), original)
        p.write_bytes(b"abc")
        p.rename(self.base / "other")
        self.assertNotEqual(prepare.tree_hash(self.base), original)

    def test_existing_symlink_not_followed(self):
        (self.base / "asset").symlink_to("nonexistent")
        self.assertRaisesRegex(ValueError, "invalid cache", prepare.acquire, self.base, "asset", "", "")


def sample_image(sdk, framework=True, version=PIN["node"]):
    platform = {"iphoneos": 2, "iphonesimulator": 7}[sdk]
    cmd = struct.pack("<6I", 0x32, 24, platform, 14 << 16, 26 << 16, 0)
    path = b"@rpath/NodeMobile.framework/NodeMobile\0".ljust(40, b"\0")
    cmd += struct.pack("<6I", 0xD if framework else 0xC, 64, 24, 0, 0, 0) + path
    header = struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 6 if framework else 2, 2, len(cmd), 0, 0)
    return header + cmd + f"v{version}\0{version}-0\0_node_start\0".encode()


class Slices(unittest.TestCase):
    def test_platform_and_linkage(self):
        for sdk in apple.SDK:
            for lib in (True, False):
                verify.check_slice(sample_image(sdk, lib), sdk, framework=lib)

    def test_old_mobile_binary(self):
        for sdk in apple.SDK:
            for version in ["24.22.1", "26.12.1"]:
                with self.assertRaisesRegex(ValueError, "wrong NodeMobile"):
                    verify.check_slice(sample_image(sdk, version=version), sdk, framework=True)

    def test_wrong_target_not_interchangeable(self):
        for sdk, other in [("iphoneos", "iphonesimulator"), ("iphonesimulator", "iphoneos")]:
            with self.assertRaisesRegex(ValueError, "wrong build platform"):
                verify.check_slice(sample_image(sdk), other, framework=True)

    def test_damaged_binary(self):
        image = sample_image("iphoneos")
        for invalid in (b"", image[:50], bytes(16) + image[16:], image.replace(b"@rpath", b"@wrong"),
                        image[:36] + bytes(4) + image[40:], image.replace(b"_node_start", b"_node_stop_")):
            with self.assertRaises(ValueError):
                verify.check_slice(invalid, "iphoneos", framework=True)


def sample_report():
    return {
        "platform": "ios", "arch": "arm64", "mobile": PIN["node"] + "-0", "node": "v" + PIN["node"],
        "ok": True, "limited": True, "jitless": True, "fs": True, "sqlite": 7, "loopback": [401, 200],
        "hash": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        "core": {"dsh": PIN["dsh"], "range": PIN["nodeRange"], "calls": 2, "textFrames": 4,
                 "completedTurns": 2, "status": "idle", "modules": 24},
    }


class Proofs(unittest.TestCase):
    native = {"family": "iPhone", "exitCode": 0, "peakRssBytes": 7, "elapsedMs": 16}

    def test_distinct_target_families(self):
        for family in ("iPhone", "iPad"):
            verify.check_report(sample_report(), dict(self.native, family=family), family)
        self.assertRaises(ValueError, verify.check_report, sample_report(), self.native, "iPad")

    def test_reject_linux_as_ios(self):
        data = dict(sample_report(), platform="linux", arch="x64", mobile=None)
        verify.check_report(data)
        self.assertRaises(ValueError, verify.check_report, data, self.native, "iPhone")

    def test_reject_false_pass(self):
        for k, bad in dict(ok=False, jitless=False, limited=False, arch="x64", mobile=None, node="v24.22.1",
                           sqlite=None, loopback=[200, 200], fs=False).items():
            self.assertRaises(ValueError, verify.check_report, dict(sample_report(), **{k: bad}), self.native, "iPhone")
        for k, bad in dict(dsh="0.2.2-rc.5", calls=3, textFrames=0, completedTurns=1, status="running").items():
            result = sample_report()
            result["core"][k] = bad
            self.assertRaises(ValueError, verify.check_report, result, self.native, "iPhone")
        for k, bad in dict(exitCode=1, elapsedMs=float("nan"), peakRssBytes=0).items():
            self.assertRaises(ValueError, verify.check_report, sample_report(), dict(self.native, **{k: bad}), "iPhone")


class Guards(unittest.TestCase):
    def test_no_non_hosted_or_private_execution(self):
        env = dict(GITHUB_ACTIONS="true", GITHUB_REPOSITORY="moduqishi/grassbag", GITHUB_REF="refs/heads/main",
                   GITHUB_EVENT_NAME="workflow_dispatch", RUNNER_ENVIRONMENT="github-hosted", RUNNER_OS="macOS",
                   RUNNER_ARCH="ARM64", REPOSITORY_VISIBILITY="public", GITHUB_SHA="a" * 40)
        with patch("platform.system", return_value="Darwin"), patch("platform.machine", return_value="arm64"):
            apple.check_runner(env)
            for k, v in dict(GITHUB_EVENT_NAME="push", RUNNER_ENVIRONMENT="self-hosted",
                             REPOSITORY_VISIBILITY="private", GITHUB_REF="refs/heads/test", GITHUB_SHA="").items():
                self.assertRaises(ValueError, apple.check_runner, dict(env, **{k: v}))

    def test_no_compile_or_cleanup_when_space_is_tight(self):
        with patch("shutil.disk_usage") as usage, patch("subprocess.Popen") as process, patch("shutil.rmtree") as rm:
            usage.return_value.free = 10 * apple.GIB
            self.assertRaisesRegex(RuntimeError, "Node compile", apple.compile_node, Path("."), "arm64")
            process.assert_not_called()
            rm.assert_not_called()

    def run_apple(self, sdk):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, RUNNER_TEMP=tmp, GITHUB_SHA="a"*40), \
             patch("apple.check_runner"), patch("apple.budget"), patch("apple.run", return_value="test"):
            apple.main(sdk)

    def test_no_node_build_on_unready_simulator_host(self):
        with patch("apple.uikit_preflight.main", side_effect=RuntimeError("iPad UIKit preflight failed")), \
             patch("apple.build") as build, patch("apple.simulate") as simulate:
            self.assertRaisesRegex(RuntimeError, "iPad UIKit", self.run_apple, "iphonesimulator")
            build.assert_not_called()
            simulate.assert_not_called()

    def test_probe_uses_the_runtime_and_types_checked_before_build(self):
        selected = ("iOS-26", {"iPhone": "phone-type", "iPad": "tablet-type"})
        with patch("apple.uikit_preflight.main", return_value=selected) as preflight, \
             patch("apple.build", return_value="probe") as build, patch("apple.simulate") as simulate:
            self.run_apple("iphonesimulator")
            preflight.assert_called_once_with()
            build.assert_called_once()
            self.assertEqual(simulate.call_args_list, [
                call("probe", "iOS-26", "iPhone", "phone-type"),
                call("probe", "iOS-26", "iPad", "tablet-type"),
            ])

    def test_unsigned_device_link_never_touches_simulators(self):
        with patch("apple.uikit_preflight.main") as preflight, \
             patch("apple.build") as build, patch("apple.simulate") as simulate:
            self.run_apple("iphoneos")
            preflight.assert_not_called()
            build.assert_called_once()
            simulate.assert_not_called()

    def test_failed_simulator_boot_only_removes_the_new_device(self):
        created = "FD063F32-E775-423E-97D6-1095EB25E79B"
        responses = [created, RuntimeError("failed to boot"), "", ""]
        with patch("apple.budget"), patch("apple.run", side_effect=responses) as commands:
            self.assertRaisesRegex(RuntimeError, "failed to boot", apple.simulate, Path("."), "iOS-26", "iPad", "iPad-QA")
        self.assertEqual([c.args[2] for c in commands.call_args_list], ["create", "bootstatus", "shutdown", "delete"])
        for call in commands.call_args_list[1:]:
            self.assertEqual(call.args[3], created)

    def test_no_existing_simulator_is_removed_if_creation_failed(self):
        with patch("apple.budget"), patch("apple.run", side_effect=RuntimeError("failed to create")) as commands:
            self.assertRaisesRegex(RuntimeError, "failed to create", apple.simulate, Path("."), "iOS-26", "iPhone", "iPhone-QA")
        self.assertEqual(commands.call_count, 1)

    def test_workflow_is_manual_and_read_only(self):
        yml = (prepare.ROOT / ".github/workflows/ios-runtime-qa.yml").read_text()
        self.assertIn("on:\n  workflow_dispatch:", yml)
        self.assertIn("permissions:\n  contents: read", yml)
        self.assertIn("persist-credentials: false", yml)
        for text in ("push:", "pull_request", "schedule:", "write:", "contents: write", "secrets.",
                     "upload-artifact", "actions/cache", "gh release", "codesign", "xcodebuild archive"):
            self.assertNotIn(text, yml)


if __name__ == "__main__":
    unittest.main()
