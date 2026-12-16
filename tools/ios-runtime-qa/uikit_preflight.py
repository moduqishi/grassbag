# SPDX-License-Identifier: MIT
"""Manual hosted simulator preflight; never builds or launches GrassBag/DSH."""
import json
import os
import pathlib
import plistlib
import re
import shutil
import subprocess
import tempfile
import time
import uuid

FAMILIES = ("iPhone", "iPad")
BID = "dev.grassbag.qa.uikitprobe"
OBJC = "#import <UIKit/UIKit.h>\n@interface Probe : UIResponder<UIApplicationDelegate>\n@property(retain, nonatomic) UIWindow *window;\n@end\n@implementation Probe\n-(BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {\n self.window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];\n self.window.rootViewController = [UIViewController new];\n [self.window makeKeyAndVisible];\n [@\"%s\" writeToFile:[NSHomeDirectory() stringByAppendingPathComponent:@\"Documents/ready\"] atomically:YES encoding:NSUTF8StringEncoding error:nil];\n return YES;\n}\n@end\nint main(int argc,char **argv) { @autoreleasepool { return UIApplicationMain(argc,argv,nil,@\"Probe\"); } }\n"

def choose(devices):
    runtimes = []
    for key in devices:
        m = re.fullmatch(r"com.apple.CoreSimulator.SimRuntime.iOS-(\d+(?:-\d+)*)", key)
        if m:
            version = tuple(map(int, m[1].split("-")))
            if version[0] >= 17:
                runtimes.append((version, key))
    for _, key in sorted(runtimes, reverse=True):
        kinds = tuple(next((d.get("deviceTypeIdentifier") for d in devices[key]
                            if d.get("isAvailable") and d.get("deviceTypeIdentifier", "").startswith(
                                "com.apple.CoreSimulator.SimDeviceType." + f + "-")), None)
                      for f in FAMILIES)
        if all(kinds):
            return key, kinds
    raise RuntimeError("no installed iOS runtime with both device families")

def guarded(env):
    want = {"GITHUB_ACTIONS":"true", "GITHUB_REPOSITORY":"moduqishi/grassbag",
            "GITHUB_EVENT_NAME":"workflow_dispatch", "GITHUB_REF":"refs/heads/main",
            "RUNNER_ENVIRONMENT":"github-hosted", "RUNNER_OS":"macOS", "RUNNER_ARCH":"ARM64",
            "REPOSITORY_VISIBILITY":"public"}
    if any(env.get(k) != v for k,v in want.items()):
        raise RuntimeError("manual public ARM64 GitHub macOS runner only")

def inventory(run, emit):
    # Only retry the read-only, potentially cold CoreSimulator inventory.
    # The runner still enforces its common wall-clock and disk budgets.
    args = ("xcrun", "simctl", "list", "devices", "available", "--json")
    try:
        raw = run(*args, timeout=45)
    except subprocess.TimeoutExpired:
        emit("Simulator inventory timed out; retrying once before any boot")
        try:
            raw = run(*args, timeout=75)
        except subprocess.TimeoutExpired as e:
            raise RuntimeError("Simulator inventory timed out twice; no device created") from e
    return json.loads(raw)["devices"]

def execute(root, run, build, exercise, emit=print):
    runtime, kinds = choose(inventory(run, emit))
    app, nonce = build(root, run)
    for family, kind in zip(FAMILIES, kinds):
        sim = lambda *args, timeout: run("xcrun","simctl",*args,timeout=timeout)
        dev = sim("create","GrassBagQA-"+str(uuid.uuid4()),kind,runtime,timeout=25)
        if str(uuid.UUID(dev)).upper() != dev.upper():
            raise RuntimeError("invalid freshly allocated simulator ID")
        try:
            sim("boot",dev,timeout=45)
            sim("bootstatus",dev,timeout=100)
            exercise(run, app, nonce, dev)
        except (RuntimeError, subprocess.SubprocessError) as e:
            raise RuntimeError(f"{family} UIKit preflight failed: {e}") from e
        finally:
            try:
                sim("shutdown",dev,timeout=20)
            except (RuntimeError, subprocess.SubprocessError):
                emit(f"{family}: shutdown failed; attempting deletion")
            sim("delete",dev,timeout=25)
        emit(f"{family}: PASS (UIKit launch marker and simulator deleted; not DSH)")
    return runtime, dict(zip(FAMILIES, kinds))

def build_probe(root, run):
    app = root / "Probe.app"
    app.mkdir()
    info = dict(CFBundleIdentifier=BID, CFBundleExecutable="Probe", CFBundleName="Probe",
                CFBundlePackageType="APPL", CFBundleVersion="1", CFBundleShortVersionString="1.0",
                MinimumOSVersion="17.0", UIDeviceFamily=[1,2], CFBundleSupportedPlatforms=["iPhoneSimulator"])
    (app / "Info.plist").write_bytes(plistlib.dumps(info))
    nonce = uuid.uuid4().hex
    root.joinpath("Probe.m").write_text(OBJC % nonce)
    sdk = run("xcrun","--sdk","iphonesimulator","--show-sdk-path",timeout=15)
    run("xcrun","--sdk","iphonesimulator","clang","-target","arm64-apple-ios17.0-simulator",
        "-isysroot",sdk,"-fobjc-arc","-framework","UIKit","-framework","Foundation",
        str(root/"Probe.m"),"-o",str(app/"Probe"),timeout=25)
    return app, nonce

def exercise_probe(run, app, nonce, dev):
    run("xcrun","simctl","install",dev,str(app),timeout=20)
    run("xcrun","simctl","launch",dev,BID,timeout=15)
    home = pathlib.Path(run("xcrun","simctl","get_app_container",dev,BID,"data",timeout=10)).resolve()
    if dev not in home.parts:
        raise RuntimeError("receipt is not from freshly created simulator")
    marker = home/"Documents"/"ready"
    for _ in range(30):
        if marker.is_file() and marker.read_text() == nonce:
            return
        time.sleep(.2)
    raise RuntimeError("missing exact UIKit launch marker")

def main():
    guarded(os.environ)
    start = time.monotonic()
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"],prefix="grassbag-preflight-") as path:
        root = pathlib.Path(path)
        def run(*args, timeout):
            if shutil.disk_usage(root).free < 4 * 2**30 and args[2:3] not in (("shutdown",),("delete",)):
                raise RuntimeError("runner free disk below 4 GiB")
            # One common 8 min work deadline; reserve another minute for cleanup.
            max_time = 540 if args[2:3] in (("shutdown",),("delete",)) else 480
            left = max_time - (time.monotonic() - start)
            if left < 1:
                raise RuntimeError("preflight wall clock exceeded")
            p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               text=True, timeout=min(timeout,left))
            if p.returncode:
                diagnostic = (p.stderr or p.stdout).strip().splitlines()[-3:]
                raise RuntimeError(f"{' '.join(args[:3])} exited {p.returncode}: " + " | ".join(diagnostic)[:550])
            return p.stdout.strip()
        return execute(root,run,build_probe,exercise_probe)

if __name__ == "__main__":
    main()
