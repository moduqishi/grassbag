# SPDX-FileCopyrightText: 2026 moduqishi
# SPDX-License-Identifier: MIT
"""Unsigned QA in one disposable, public-repository, GitHub-hosted macOS job."""
import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import signal
import subprocess
import tempfile
import time
import uuid

from prepare import HERE, prepare, require, tree_hash
from verify import binary, check_report

GIB = 1 << 30
APP_ID = "dev.grassbag.qa.iosdsh"
SDK = {
    "iphoneos": ("arm64", "arm64-apple-ios17.0", "iPhoneOS"),
    "iphonesimulator": ("arm64-simulator", "arm64-apple-ios17.0-simulator", "iPhoneSimulator"),
}


def check_runner(env):
    required = {
        "GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "moduqishi/grassbag", "GITHUB_REF": "refs/heads/main",
        "GITHUB_EVENT_NAME": "workflow_dispatch", "RUNNER_ENVIRONMENT": "github-hosted",
        "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64", "REPOSITORY_VISIBILITY": "public",
    }
    require(all(env.get(k) == v for k, v in required.items()), "manual public GitHub macOS QA only")
    require(platform.system() == "Darwin" and platform.machine() == "arm64", "Apple Silicon required")
    require(re.fullmatch(r"[a-f0-9]{40}", env.get("GITHUB_SHA", "")), "missing source revision")


def budget(stage, path, minimum=1.5, *, quiet=False):
    free = shutil.disk_usage(path).free / GIB
    if not quiet:
        print(f"{stage}: {free:.2f} GiB available, require {minimum:g} GiB", flush=True)
    if free < minimum:
        raise RuntimeError(f"{stage}: only {free:.2f} GiB remains; aborting without cleaning shared files")


def run(*cmd, timeout=45):
    return subprocess.check_output(cmd, text=True, timeout=timeout).strip()


def compile_node(source, arch):
    # Limit long builds by *measured* free space, elapsed time and job timeout.
    # Only this subprocess group is ever terminated. Never clean runner caches.
    budget("Node compile", source, 10.5)
    env = {key: os.environ[key] for key in ("PATH", "HOME", "TMPDIR", "LANG", "DEVELOPER_DIR") if key in os.environ}
    env.update(NODEJS_MOBILE_FLAVOR="full", PYTHONDONTWRITEBYTECODE="1")
    started = time.monotonic()
    with (source.parent / "build.log").open("w") as log:
        child = subprocess.Popen(["bash", "tools/ios_framework_prepare.sh", arch], cwd=source,
                                 stdout=log, stderr=subprocess.STDOUT, start_new_session=True, env=env)
        try:
            last = -1
            while child.poll() is None:
                elapsed = time.monotonic() - started
                tick = int(elapsed / 300)
                budget("Node compile/link", source, quiet=(tick == last))
                last = tick
                require(elapsed < 240 * 60, "Node compile exceeded 240 min")
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    pass
        finally:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGTERM)
                try:
                    child.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait(timeout=10)
        if child.returncode != 0:
            # No raw log uploads. Print only a bounded diagnostic for the failed compiler.
            with (source.parent / "build.log").open("rb") as stream:
                stream.seek(max(0, stream.seek(0, os.SEEK_END) - 8192))
                for line in stream.read().decode(errors="replace").splitlines()[-12:]:
                    print("compiler: " + line[:500])
            raise RuntimeError(f"Node compilation failed ({child.returncode})")


def build(sdk, root):
    arch, target, platform_name = SDK[sdk]
    app = root / "GBLocalProbe.app"
    app.mkdir()
    with tempfile.TemporaryDirectory(dir=root) as temp:
        work = Path(temp)
        source = work / "node"
        source_report = prepare("mobile", work / "cache", source, fetch=True)
        pin = prepare("fixture", work / "cache", app / "Fixture", fetch=True)
        require(pin["payloadSha256"] == (HERE / "payload.sha256").read_text().strip(), "payload drift")
        print(json.dumps({"source": source_report, "fixture": pin}), flush=True)
        compile_node(source, arch)
        budget("QA app link", root)
        product = source / ("out_ios_" + arch) / (sdk + "-arm64") / ("Release-" + sdk)
        framework = app / "Frameworks/NodeMobile.framework"
        shutil.copytree(product / framework.name, framework)
        lib = framework / "NodeMobile"
        framework_sha = binary(lib, sdk, framework=True)
        symbols = run("xcrun", "nm", "-gjU", lib)
        require("_node_start" in symbols.splitlines(), "node_start not exported")
        with (HERE / "fixture/Info.plist").open("rb") as f:
            info = plistlib.load(f)
        require(info["CFBundleIdentifier"] == APP_ID and info["UIDeviceFamily"] == [1, 2], "bad probe target")
        info["CFBundleSupportedPlatforms"] = [platform_name]
        (app / "Info.plist").write_bytes(plistlib.dumps(info))
        program = app / info["CFBundleExecutable"]
        sysroot = run("xcrun", "--sdk", sdk, "--show-sdk-path")
        run("xcrun", "--sdk", sdk, "clang", "-target", target, "-isysroot", sysroot, "-fobjc-arc",
            "-framework", "UIKit", "-framework", "Foundation", "-F", framework.parent, "-framework", "NodeMobile",
            "-Wl,-rpath,@executable_path/Frameworks", HERE / "fixture/Probe.m", "-o", program, timeout=120)
        program_sha = binary(program, sdk, framework=False)
        require(tree_hash(app / "Fixture") == pin["payloadSha256"], "payload changed during build")
        print(json.dumps({"sdk": sdk, "result": "linked-only", "frameworkSha256": framework_sha,
                          "probeSha256": program_sha}), flush=True)
    # The large source and build tree is gone before any Simulator is created.
    return app


def select_devices(devices):
    # Pick *types* already supported by the same, installed runtime. Never boot,
    # replace, uninstall from or reset any existing simulator.
    for key in sorted((k for k in devices if re.fullmatch(r"com.apple.CoreSimulator.SimRuntime.iOS-[0-9-]+", k)),
                      key=lambda k: tuple(map(int, k.split("iOS-")[1].split("-"))), reverse=True):
        if int(key.split("iOS-")[1].split("-")[0]) < 17:
            continue
        types = {}
        for device in devices[key]:
            if not device.get("isAvailable"):
                continue
            kind = device.get("deviceTypeIdentifier", "")
            for family in ("iPhone", "iPad"):
                if kind.startswith("com.apple.CoreSimulator.SimDeviceType." + family + "-"):
                    types.setdefault(family, kind)
        if len(types) == 2:
            return key, types
    raise RuntimeError("no installed iOS >=17 runtime with both iPhone and iPad; no runtime downloaded")


def simulate(app, runtime, family, kind):
    budget(f"{family} simulator boot", app, 4)
    name = "GrassBagQA-" + str(uuid.uuid4())
    device = run("xcrun", "simctl", "create", name, kind, runtime)
    require(str(uuid.UUID(device)).upper() == device.upper(), "bad fresh simulator ID")
    try:
        run("xcrun", "simctl", "bootstatus", device, "-b", timeout=180)
        budget(f"{family} simulator install", app)
        run("xcrun", "simctl", "install", device, app, timeout=90)
        run("xcrun", "simctl", "launch", device, APP_ID)
        data = Path(run("xcrun", "simctl", "get_app_container", device, APP_ID, "data"))
        require(data.is_absolute() and device in data.parts, "unexpected simulator data scope")
        home = data / "Library/Application Support/GrassBagOfflineProbe"
        started = time.monotonic()
        while not all((home / filename).is_file() for filename in ("native.json", "node.json")):
            require(time.monotonic() - started < 55, family + " probe timed out")
            budget(f"{family} offline probe", app, quiet=True)
            time.sleep(0.5)
        native = json.loads((home / "native.json").read_text())
        node = json.loads((home / "node.json").read_text())
        check_report(node, native, family)
        # No arbitrary logs, paths, prompts, private files, credentials or artifacts.
        print(json.dumps({"family": family, "runtime": runtime, "type": kind, "result": "simulator-only",
                          "node": node["node"], "mobile": node["mobile"], "core": node["core"],
                          "loopback": node["loopback"], "elapsedMs": native["elapsedMs"],
                          "peakRssBytes": native["peakRssBytes"]}), flush=True)
    finally:
        try:
            run("xcrun", "simctl", "shutdown", device, timeout=45)
        except subprocess.SubprocessError:
            print("Fresh simulator did not shut down cleanly")
        run("xcrun", "simctl", "delete", device, timeout=60)


def main(sdk):
    check_runner(os.environ)
    with tempfile.TemporaryDirectory(prefix="grassbag-ios-", dir=os.environ["RUNNER_TEMP"]) as temp:
        root = Path(temp).resolve()
        require(not any(c.isspace() for c in str(root)), "mobile recipe requires a space-free build path")
        budget("Before fetching source", root, 12)
        print(json.dumps({"sdk": sdk, "git": os.environ["GITHUB_SHA"], "xcode": run("xcodebuild", "-version"),
                          "sdkVersion": run("xcrun", "--sdk", sdk, "--show-sdk-version")}), flush=True)
        # Fail missing SDK/UIKit, bad source or absent runtimes before a multi-hour Node build.
        run("xcrun", "--sdk", sdk, "clang", "-target", SDK[sdk][1],
            "-isysroot", run("xcrun", "--sdk", sdk, "--show-sdk-path"), "-fobjc-arc",
            "-fsyntax-only", HERE / "fixture/Probe.m", timeout=90)
        if sdk == "iphonesimulator":
            inventory = json.loads(run("xcrun", "simctl", "list", "devices", "available", "--json"))
            runtime, devices = select_devices(inventory["devices"])
        app = build(sdk, root)
        if sdk == "iphonesimulator":
            for family in ("iPhone", "iPad"):
                simulate(app, runtime, family, devices[family])
        else:
            print("Unsigned device slice link only. No device was installed, signed or tested.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", choices=SDK)
    main(parser.parse_args().sdk)
