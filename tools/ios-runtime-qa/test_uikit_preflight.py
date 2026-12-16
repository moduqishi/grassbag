# SPDX-License-Identifier: MIT
import json
import pathlib
import subprocess
import unittest
import uuid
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
            self.assertTrue(execute(pathlib.Path("."),run,build,check,lambda _:None))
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
    def test_personal_mac_and_private_repo_are_rejected(self):
        with self.assertRaises(RuntimeError):
            guarded({"RUNNER_OS":"macOS","RUNNER_ARCH":"ARM64","REPOSITORY_VISIBILITY":"private"})
