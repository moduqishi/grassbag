# SPDX-License-Identifier: MIT
"""Read-only gate for a reviewed device framework; never runs or packages it."""
import argparse
import hashlib
import json
import mmap
import os
from pathlib import Path
import platform
import plistlib
import re
import stat
import struct
import subprocess
import sys
import tempfile
import unicodedata

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ios-runtime-qa"))
from prepare import PIN, digest, require, tree_hash
from verify import binary, check_slice

FORMAT = "grassbag/iphoneos-framework-intake/1"
DSH_VERSION = "0.3.0-rc.3"
DSH_NODE_RANGE = "^24.22.3 || >=26.13.1"
DSH_SRI = "sha512-ASBp5S7iLwPiXq4F2ieQm7dxuXJllid2BcKgxkI2kkOUBIZBXbXblhIBP44Oes+Uq/j5189J6/nIPgcXTNPxUA=="
SOURCE = {k: PIN[k] for k in ("node", "sourceSha256", "recipe", "recipeSha256", "stagedSourceSha256")}
PROBE_C = """
extern int node_start(int, char **);
int main(int argc, char **argv) {
    return node_start(argc, argv);
}
"""
NOTICES = {"Node-LICENSE.txt", "Mobile-LICENSE.txt", "Mobile-NOTICE.md", "Polywasm-LICENSE.md"}


def read_small(path, limit):
    require(not path.is_symlink() and path.is_file(), "not a regular metadata file")
    require(0 < path.stat().st_size <= limit, "invalid metadata size")
    with path.open("rb") as source:
        data = source.read(limit + 1)
    require(0 < len(data) <= limit, "invalid metadata length")
    return data


def semver_tuple(raw):
    require(isinstance(raw, str) and re.fullmatch(r"[1-9]\d?\.\d{1,2}(?:\.\d{1,2})?", raw), "bad SDK or OS version")
    chars = tuple(map(int, raw.split(".")))
    return chars if len(chars) == 3 else chars + (0,)


def macho_versions(path):
    def version(bits):
        return (bits >> 16, (bits >> 8) & 255, bits & 255)
    with path.open("rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as data:
        check_slice(data, "iphoneos", framework=True)
        _, _, subtype, _, count = struct.unpack_from("<5I", data)
        require(subtype & 0xFFFFFF == 0, "expected generic arm64 device ABI")
        pos = 32
        for _ in range(count):
            cmd, n = struct.unpack_from("<2I", data, pos)
            if cmd == 0x32:  # LC_BUILD_VERSION; its shape and platform were validated above.
                minimum, sdk = struct.unpack_from("<2I", data, pos + 12)
                return version(minimum), version(sdk)
            pos += n
    raise ValueError("missing device build version")


def checked_tree(root, max_bytes):
    require(root.is_dir() and not root.is_symlink(), "missing real input directory")
    count, total, seen = 0, 0, set()
    for item in root.rglob("*"):
        name = unicodedata.normalize("NFC", item.relative_to(root).as_posix()).casefold()
        require(name not in seen, "case-insensitive package path collision")
        seen.add(name)
        st = item.lstat()
        require(stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode), "symlink or special package entry")
        require(stat.S_ISDIR(st.st_mode) or st.st_nlink == 1, "hard-linked package entry")
        count += 1
        if stat.S_ISREG(st.st_mode):
            total += st.st_size
        require(count <= 2048 and total <= max_bytes, "package input exceeds audit bounds")
    return tree_hash(root)


def inspect(root, trusted_receipt_sha, planned_minimum):
    require(root.is_dir() and not root.is_symlink(), "invalid input root")
    require(re.fullmatch(r"[a-f0-9]{64}", trusted_receipt_sha), "reviewed receipt SHA-256 required")
    raw = read_small(root / "receipt.json", 32 * 1024)
    require(hashlib.sha256(raw).hexdigest() == trusted_receipt_sha, "reviewed receipt hash mismatch")
    receipt = json.loads(raw)
    require(SOURCE["node"] == "24.22.3" and receipt["format"] == FORMAT and receipt["source"] == SOURCE,
            "unexpected source/recipe pins")
    require(receipt["targetDsh"] == {"version": DSH_VERSION, "nodeRange": DSH_NODE_RANGE, "npmIntegrity": DSH_SRI},
            "unexpected DSH version or npm pin")
    build = receipt["build"]
    require(build["target"] == "iphoneos-arm64" and build["flavor"] == "full" and build["jit"] == "disabled",
            "expected full JITless iphoneos-arm64 build receipt")
    require(re.fullmatch(r"[a-f0-9]{40}", build["sourceRevision"]) and
            re.fullmatch(r"[A-Za-z0-9]{3,18}", build["xcodeBuild"]), "builder revision/build number missing")
    reported_sdk = semver_tuple(build["iphoneosSdk"])
    app_min = semver_tuple(planned_minimum)

    f = root / "NodeMobile.framework"
    require(checked_tree(f, 512 << 20) == receipt["frameworkTreeSha256"], "framework tree mismatch")
    executable = f / "NodeMobile"
    require(executable.is_file() and digest(executable) == receipt["binarySha256"], "framework binary mismatch")
    info = plistlib.loads(read_small(f / "Info.plist", 128 << 10))
    require(info["CFBundleExecutable"] == "NodeMobile" and info["CFBundlePackageType"] == "FMWK" and
            info["CFBundleSupportedPlatforms"] == ["iPhoneOS"], "unexpected framework bundle/platform metadata")
    fw_min, sdk = macho_versions(executable)
    require(fw_min == semver_tuple(info["MinimumOSVersion"]) and fw_min <= app_min <= sdk,
            "framework is incompatible with the planned deployment target")
    require(sdk == reported_sdk, "builder iPhoneOS SDK does not match Mach-O")

    notices = root / "notices"
    checked_tree(notices, 5 << 20)
    require(set(receipt["noticeSha256"]) == NOTICES and {p.name for p in notices.iterdir()} == NOTICES,
            "expected Node, Mobile recipe and PolyWasm notices")
    for name in sorted(NOTICES):
        require(hashlib.sha256(read_small(notices / name, 2 << 20)).hexdigest() == receipt["noticeSha256"][name],
                "notice hash mismatch: " + name)

    return {"check": "static-input-only", "iphoneosSdk": ".".join(map(str,sdk)),
            "minimumOS": ".".join(map(str,fw_min)), "frameworkSha256": receipt["frameworkTreeSha256"],
            "binarySha256": receipt["binarySha256"], "ready": False}


def link_only(root, trusted_receipt_sha, planned_minimum):
    require(platform.system() == "Darwin" and platform.machine() == "arm64", "link check requires Apple Silicon macOS")
    proof = inspect(root, trusted_receipt_sha, planned_minimum)
    root = root.resolve()
    executable = root / "NodeMobile.framework" / "NodeMobile"
    with tempfile.TemporaryDirectory(prefix="grassbag-ios-link-") as temp:
        work = Path(temp)
        def run(*args):
            return subprocess.check_output(("/usr/bin/xcrun","--no-cache",*args), cwd=work,
                                           env=dict(os.environ, TMPDIR=str(work)), text=True, timeout=25).strip()

        sdk = run("--sdk", "iphoneos", "--show-sdk-path")
        sdk_version = run("--sdk", "iphoneos", "--show-sdk-version")
        require(semver_tuple(sdk_version) >= semver_tuple(planned_minimum), "linker SDK below target")
        require("_node_start" in run("--sdk", "iphoneos", "nm", "-gjU", str(executable)).splitlines(),
                "framework does not export _node_start")
        source, out = work / "link.c", work / "link-probe"
        source.write_text(PROBE_C, encoding="utf8")
        run("--sdk", "iphoneos", "clang", "-target", f"arm64-apple-ios{planned_minimum}",
            "-isysroot", sdk, "-Wl,-rpath,@executable_path/Frameworks", "-Wl,-no_adhoc_codesign",
            str(source), str(executable), "-o", str(out))
        proof["probeSha256"] = binary(out, "iphoneos", framework=False)
        proof["linkerSDK"] = sdk_version
    require(inspect(root, trusted_receipt_sha, planned_minimum)["binarySha256"] == proof["binarySha256"],
            "framework changed during link check")
    proof["check"] = "unsigned-link-only"
    return proof


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", type=Path, required=True)
    parser.add_argument("--reviewed-receipt-sha256", required=True)
    parser.add_argument("--qa-deployment-target", required=True)
    parser.add_argument("--link-only", action="store_true")
    args = parser.parse_args()
    verify = link_only if args.link_only else inspect
    try:
        print(json.dumps(verify(args.input, args.reviewed_receipt_sha256, args.qa_deployment_target)))
    except (ValueError, KeyError, OSError, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        parser.exit(1, f"Framework intake denied: {error}\n")


if __name__ == "__main__":
    main()
