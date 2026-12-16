# SPDX-License-Identifier: MIT
import json
import pathlib
import subprocess
import unittest
import uuid
from unittest.mock import Mock
from uikit_preflight import choose, execute, guarded

K="com.apple.CoreSimulator.SimRuntime.iOS-27-0"
DEV=[dict(isAvailable=True,deviceTypeIdentifier=f"com.apple.CoreSimulator.SimDeviceType.{kind}-Test")
     for kind in ("iPhone","iPad")]

class Preflight(unittest.TestCase):
    def helper(self, fail=None):
        seq=[]
        ids=[]
        def run(*args,timeout):
            cmd,args=args[2],args[3:]
            seq.append((cmd,args))
            if cmd=="list":
                return json.dumps({"devices":{K:DEV}})
            if cmd=="create":
                ids.append(str(uuid.uuid4()))
                return ids[-1]
            if cmd==fail:
                raise subprocess.TimeoutExpired(cmd,timeout)
        def build(root,run):
            seq.append(("compile",()))
            return "app","nonce"
        def check(run,app,nonce,dev):
            self.assertEqual((app,nonce),("app","nonce"))
            seq.append(("marker",(dev,)))
            if fail=="marker":
                raise RuntimeError("missing marker")
        if fail in ("boot","bootstatus","marker"):
            with self.assertRaisesRegex(RuntimeError,"iPhone UIKit preflight failed"):
                execute(pathlib.Path("."),run,build,check,lambda _:None)
        else:
            self.assertEqual(execute(pathlib.Path("."),run,build,check,lambda _:None),
                             (K, {"iPhone": DEV[0]["deviceTypeIdentifier"], "iPad": DEV[1]["deviceTypeIdentifier"]}))
        self.assertEqual([v[0] for k,v in seq if k=="delete"],ids)
        return [k for k,v in seq]
    def test_two_families_one_compile_and_no_parallel_boot(self):
        self.assertEqual(self.helper(),["list","compile","create","boot","bootstatus","marker","shutdown","delete",
                                         "create","boot","bootstatus","marker","shutdown","delete"])
    def test_boot_timeout_stops_after_first_and_cleans(self):
        self.assertEqual(self.helper("boot"),["list","compile","create","boot","shutdown","delete"])
    def test_readiness_timeout_stops_after_first_and_cleans(self):
        self.assertEqual(self.helper("bootstatus"),["list","compile","create","boot","bootstatus","shutdown","delete"])
    def test_marker_required(self):
        self.assertEqual(self.helper("marker"),["list","compile","create","boot","bootstatus","marker","shutdown","delete"])
    def test_shutdown_timeout_still_deletes_both_owned_devices(self):
        self.assertEqual(self.helper("shutdown").count("delete"),2)
    def test_missing_family_rejects_without_boot(self):
        with self.assertRaises(RuntimeError):
            choose({K:DEV[:1]})
    def test_both_families_must_exist_on_same_runtime(self):
        older = "com.apple.CoreSimulator.SimRuntime.iOS-26-2"
        with self.assertRaises(RuntimeError):
            choose({older: DEV[:1], K: DEV[1:]})
        self.assertEqual(choose({older: DEV, K: DEV})[0], K)
    def test_cold_inventory_retries_only_the_read_then_continues(self):
        run = Mock(side_effect=[subprocess.TimeoutExpired("list", 45), json.dumps({"devices": {K: DEV}})])
        build = Mock(side_effect=RuntimeError("reached compiler"))
        with self.assertRaisesRegex(RuntimeError, "reached compiler"):
            execute(pathlib.Path("."), run, build, Mock(), Mock())
        build.assert_called_once()
        self.assertEqual([c.kwargs["timeout"] for c in run.call_args_list], [45, 75])
        for call in run.call_args_list:
            self.assertEqual(call.args, ("xcrun", "simctl", "list", "devices", "available", "--json"))
    def test_inventory_stops_before_build_on_timeout_or_other_errors(self):
        for error, expected, count in [
            (subprocess.TimeoutExpired("list", 45), "inventory timed out twice", 2),
            (RuntimeError("runner free disk below 4 GiB"), "runner free disk", 1),
        ]:
            with self.subTest(error=error):
                run, build = Mock(side_effect=error), Mock()
                with self.assertRaisesRegex(RuntimeError, expected):
                    execute(pathlib.Path("."), run, build, Mock(), Mock())
                build.assert_not_called()
                self.assertEqual(run.call_count, count)
    def test_personal_mac_and_private_repo_are_rejected(self):
        with self.assertRaises(RuntimeError):
            guarded({"RUNNER_OS":"macOS","RUNNER_ARCH":"ARM64","REPOSITORY_VISIBILITY":"private"})
