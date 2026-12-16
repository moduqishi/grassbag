# SPDX-License-Identifier: MIT
"""Logs-only, device-only dispatcher for the dedicated public QA branch."""
import base64
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import struct
import subprocess
import sys
import tempfile

from device_build import (DSH_NAME, DSH_SRI, DSH_URL, GIB, RESERVE, ROOT, SOURCE,
                          START, acquire, free_bytes, semver_tuple)

BRANCH = "refs/heads/qa/ios-node24-device-rc3"
SIGNER = "5BE8A3F6C8A5C01D106C0AD820B1A390B168D356"
CHECKSUMS = "06d17307d84ec057dd2783863f12cb228c9273f9424b330532e4e3699f5d47c9"
NOTICES = {
    "Node-LICENSE.txt": "c373dabed995013e091b1908996a69a1647ef19d400e6c1fd4b7fb06d8bc0f66",
    "Mobile-LICENSE.txt": "66233b87054d6bca9b0c2f23b027bb2caf1ebd961a6f981616d098dade33af34",
    "Mobile-NOTICE.md": "8d4d85eeb410ddd9017344e11447ce30639961f4848a58df75e7aee8fa55133c",
    "Polywasm-LICENSE.md": "1543171ed5a2ff2868d52d52f2b9ddcc6c0931117ead26b769cdd610d934006d",
}
SHA = r"[a-f0-9]{64}"
TOOL_PROBE = '''#import <UIKit/UIKit.h>
int main(int argc, char **argv) { @autoreleasepool { return UIApplicationMain(argc, argv, nil, nil); } }
'''


def must(ok):
    if not ok:
        raise ValueError("unexpected runner evidence")


def run(*argv, timeout=25, env=None):
    # Never forward command output or raw stderr into a public workflow log.
    return subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          check=True, timeout=timeout, env=env, encoding="utf-8").stdout.strip()


def toolchain(work):
    developer = run("/usr/bin/xcode-select", "-p")
    must(Path(developer).is_absolute() and Path(developer).is_dir())
    env = dict(os.environ, DEVELOPER_DIR=developer, TMPDIR=str(work))
    text = run("/usr/bin/xcodebuild", "-version", env=env)
    ids = re.findall(r"^Build version ([A-Za-z0-9]{3,18})$", text, re.M)
    must(len(ids) == 1)
    sdk = run("/usr/bin/xcrun", "--no-cache", "--sdk", "iphoneos", "--show-sdk-version", env=env)
    sysroot = run("/usr/bin/xcrun", "--no-cache", "--sdk", "iphoneos", "--show-sdk-path", env=env)
    must(semver_tuple(sdk) >= (17, 0, 0) and Path(sysroot).is_dir())
    source, binary = work / "sdk-probe.m", work / "sdk-probe"
    source.write_text(TOOL_PROBE, encoding="utf-8")
    run("/usr/bin/xcrun", "--no-cache", "--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios17.0",
        "-isysroot", sysroot, "-fobjc-arc", "-framework", "UIKit", "-framework", "Foundation",
        "-Wl,-no_adhoc_codesign", str(source), "-o", str(binary), env=env, timeout=55)
    data = binary.read_bytes()
    magic, cpu, abi, kind, count, length = struct.unpack_from("<6I", data)
    must((magic, cpu, abi & 0xFFFFFF, kind) == (0xFEEDFACF, 0x0100000C, 0, 2))
    bounds, pos, platforms = 32 + length, 32, []
    must(bounds <= len(data) and count <= length // 8)
    for _ in range(count):
        must(pos + 8 <= bounds)
        tag, size = struct.unpack_from("<2I", data, pos)
        must(size >= 8 and size % 8 == 0 and pos + size <= bounds and tag != 0x1D)
        if tag == 0x32:
            must(size >= 24)
            plat, minimum, encoded_sdk = struct.unpack_from("<3I", data, pos + 8)
            major, minor, patch = semver_tuple(sdk)
            must(minimum == (17 << 16) and encoded_sdk == ((major << 16) | (minor << 8) | patch))
            platforms.append(plat)
        pos += size
    must(pos == bounds and platforms == [2])
    return developer, ids[0], sdk


def obtain_public_inputs(cache):
    node = SOURCE["node"]
    name = f"node-v{node}.tar.xz"
    release = f"https://nodejs.org/dist/v{node}"
    sums = acquire(cache, "SHASUMS256.txt", f"{release}/SHASUMS256.txt", CHECKSUMS, fetch=True, limit=65536)
    # This is the exact immutable checksum list that the maintainer independently
    # verified against the pinned upstream release signer. Match the source line.
    expected = f"{SOURCE['sourceSha256']}  {name}"
    must(sums.read_text(encoding="ascii").splitlines().count(expected) == 1)
    acquire(cache, name, f"{release}/{name}", SOURCE["sourceSha256"], fetch=True)
    acquire(cache, "recipe.tgz", f"https://codeload.github.com/fogtape/nodejs-mobile/tar.gz/{SOURCE['recipe']}",
            SOURCE["recipeSha256"], fetch=True, limit=2 << 20)
    acquire(cache, DSH_NAME, DSH_URL, base64.b64decode(DSH_SRI[7:], validate=True).hex(), fetch=True,
            algorithm="sha512", limit=16 << 20)


def approved_run(revision, run_root, developer, xcode, sdk):
    must(xcode == os.environ.get("QA_XCODE_BUILD") and semver_tuple(sdk) == semver_tuple(os.environ.get("QA_IPHONEOS_SDK", "")))
    cache = run_root / "offline-inputs"
    cache.mkdir()
    obtain_public_inputs(cache)
    venv = run_root / "build-python"
    run(sys.executable, "-B", "-m", "venv", str(venv), timeout=90)
    py = venv / "bin" / "python3"
    run(str(py), "-B", "-m", "pip", "install", "--require-hashes", "--no-deps", "--only-binary=:all:",
        "--no-cache-dir", "--index-url", "https://pypi.org/simple", "-r",
        str(ROOT / "tools/ios-runtime-qa/build-requirements.txt"), timeout=120)
    print('{"phase":"device-build-started","sdk":"iphoneos","flavor":"full"}', flush=True)
    report = json.loads(run(str(py), "-B", str(Path(__file__).with_name("device_build.py")),
                            "--scratch", str(run_root), "--offline-cache", str(cache), "--developer-dir", developer,
                            "--xcode-build", xcode, "--iphoneos-sdk", sdk, "--qa-deployment-target", "17.0",
                            "--build-approved-revision", revision, timeout=257 * 60))
    package = Path(report["inputDirectory"]).resolve(strict=True)
    must(package.parent.parent == run_root and package.name == "input")
    raw = (package / "receipt.json").read_bytes()
    receipt = json.loads(raw)
    must(receipt["source"] == SOURCE and receipt["noticeSha256"] == NOTICES and receipt["build"]["sourceRevision"] == revision)
    must(report["check"] == "unsigned-link-only" and report["ready"] is False and
         report["builderReceiptSha256"] == hashlib.sha256(raw).hexdigest())
    allowed = ("frameworkSha256", "binarySha256", "builderReceiptSha256", "probeSha256")
    for key in allowed:
        must(re.fullmatch(SHA, report[key]) is not None)
    must(semver_tuple(report["iphoneosSdk"]) == semver_tuple(sdk) and semver_tuple(report["minimumOS"]) <= (17, 0, 0))
    floor = report["minimumObservedFreeBytes"]
    must(type(floor) is int and floor >= RESERVE)
    return {**{key: report[key] for key in allowed}, "noticeSha256": NOTICES, "check": "unsigned-link-only",
            "nodeSignerFingerprint": SIGNER, "reviewedNodeChecksumsSha256": CHECKSUMS,
            "floorObservedFreeGiB": round(floor / GIB, 2), "minimumOS": report["minimumOS"],
            "noDeviceInstallOrExecution": True, "artifactSaved": False, "ready": False}


def main():
    mode = os.environ.get("QA_MODE")
    phase = "runner-guard"
    try:
        required = {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": BRANCH,
                    "GITHUB_REPOSITORY": "moduqishi/grassbag", "QA_REPOSITORY_VISIBILITY": "public",
                    "RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64"}
        must(all(os.environ.get(key) == value for key, value in required.items()))
        must(platform.system() == "Darwin" and platform.machine() == "arm64")
        revision = os.environ.get("QA_REVIEWED_REVISION", "")
        must(re.fullmatch(r"[a-f0-9]{40}", revision) and revision == os.environ.get("GITHUB_SHA") and
             revision == run("/usr/bin/git", "rev-parse", "HEAD"))
        must(mode in ("preflight", "device-build") and Path.cwd() == ROOT)
        scratch = Path(os.environ["RUNNER_TEMP"]).resolve(strict=True)
        phase = "disk-gate"
        free = free_bytes(scratch, START)
        with tempfile.TemporaryDirectory(prefix="ios-device-proof-", dir=scratch) as temp:
            work = Path(temp).resolve(strict=True)
            phase = "apple-sdk-preflight"
            developer, xcode, sdk = toolchain(work)
            proof = {"revision": revision, "slice": "iphoneos-arm64", "xcodeBuild": xcode, "iphoneosSdk": sdk,
                     "nodeVersion": SOURCE["node"], "startFreeGiB": round(free / GIB, 2), "artifactSaved": False}
            if mode == "preflight":
                proof.update(check="unsigned-uikit-sdk-only", frameworkBuilt=False, ready=False)
            else:
                phase = "reviewed-device-build-or-validation"
                proof.update(approved_run(revision, work, developer, xcode, sdk))
            print(json.dumps(proof, sort_keys=True))
    except (KeyError, OSError, ValueError, struct.error, subprocess.SubprocessError):
        print(json.dumps({"check": "denied-or-failed", "phase": phase, "artifactSaved": False, "ready": False}))
        raise SystemExit(1) from None


if __name__ == "__main__":
    main()
