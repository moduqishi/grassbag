# SPDX-FileCopyrightText: 2026 moduqishi
# SPDX-License-Identifier: MIT
"""Checks shared by host smoke, Apple slice link and simulator runs."""
import argparse
import json
import math
import mmap
from pathlib import Path
import platform
import struct
import subprocess
import tempfile

from prepare import HERE, PIN, digest, require, tree_hash


def check_slice(data, sdk, *, framework):
    # Both devices and Apple Silicon simulators are arm64. lipo alone cannot
    # distinguish them. Check CPU, object kind, platform, minimum OS and linkage.
    require(len(data) >= 32, "truncated Mach-O")
    magic, cpu, _, kind, count, size = struct.unpack_from("<6I", data)
    require(magic == 0xFEEDFACF and cpu == 0x0100000C, "expected thin arm64 Mach-O")
    require(kind == (6 if framework else 2), "expected dylib or executable")
    end, pos = size + 32, 32
    require(end <= len(data) and count <= size // 8, "bad command table")
    platforms, linked = [], False
    for _ in range(count):
        require(pos + 8 <= end, "truncated load command")
        cmd, length = struct.unpack_from("<II", data, pos)
        require(length >= 8 and length % 8 == 0 and pos + length <= end, "bad command bound")
        if cmd == 0x32:  # LC_BUILD_VERSION
            require(length >= 24, "missing build version")
            target, minimum, xcode_sdk = struct.unpack_from("<3I", data, pos + 8)
            require(0 < minimum <= 17 << 16 and xcode_sdk >= minimum, "unsupported deployment target")
            platforms.append(target)
        elif cmd == (0xD if framework else 0xC):  # LC_ID_DYLIB or LC_LOAD_DYLIB
            require(length >= 24, "truncated dylib command")
            name = struct.unpack_from("<I", data, pos + 8)[0]
            require(24 <= name < length, "bad dylib name")
            linked |= data[pos + name:pos + length].rstrip(b"\0") == b"@rpath/NodeMobile.framework/NodeMobile"
        pos += length
    require(pos == end and platforms == [{"iphoneos": 2, "iphonesimulator": 7}[sdk]],
            "wrong build platform (simulator/device mix-up)")
    require(linked, "NodeMobile not linked at expected rpath")
    if framework:
        # A necessary sanity check, not a substitute for executing the slice.
        for marker in ["v" + PIN["node"], PIN["node"] + "-0", "_node_start"]:
            require(data.find(marker.encode() + b"\0") >= 0, "wrong NodeMobile version or entry point")


def binary(path, sdk, *, framework):
    with path.open("rb") as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as data:
        check_slice(data, sdk, framework=framework)
    return digest(path)


def check_report(report, native=None, family=None):
    ios = family is not None
    require((family in ("iPhone", "iPad")) if ios else native is None, "bad target")
    require(report.get("ok") is True, "offline fixture did not complete")
    require((report.get("platform"), report.get("arch"), report.get("mobile")) == (
        ("ios", "arm64", PIN["node"] + "-0") if ios else ("linux", "x64", None)), "wrong host/runtime")
    require(report.get("node") == "v" + PIN["node"] and report.get("limited") is True
            and report.get("jitless") is True, "unexpected version or runtime flags")
    require(report.get("fs") is True and report.get("sqlite") == 7 and report.get("loopback") == [401, 200]
            and report.get("hash") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "filesystem, SQLite, crypto or authenticated loopback failed")
    require(report.get("core") == {
        "dsh": PIN["dsh"], "range": PIN["nodeRange"], "calls": 2, "textFrames": 4,
        "completedTurns": 2, "status": "idle", "modules": len(PIN["packages"]) - 1,
    }, "wrong DSH contract, stream or turn count")
    if ios:
        require(native and native.get("family") == family and native.get("exitCode") == 0, "native probe failed")
        for field in ("elapsedMs", "peakRssBytes"):
            value = native.get(field)
            require(type(value) in (int, float) and math.isfinite(value) and value > 0, "missing native metrics")


def host_smoke(node, source, payload):
    require(platform.system() == "Linux" and platform.machine() == "x86_64", "Linux x64 host required")
    require(digest(node) == PIN["linuxBinarySha256"], "unexpected Linux node binary")
    require(tree_hash(source) == PIN["stagedSourceSha256"], "modified source tree")
    require(tree_hash(payload) == (HERE / "payload.sha256").read_text().strip(), "modified test payload")
    shim = HERE / "host-wasm.cjs"
    wasm = source / "deps/polywasm/polywasm.js"
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp).resolve()
        env = {"HOME": tmp, "TMPDIR": tmp, "GRASSBAG_DSH_SOCKET_ROOT": tmp, "GRASSBAG_TEST_WASM": str(wasm)}
        subprocess.run([node, "--jitless", "--no-global-search-paths", "--no-addons", "--permission",
                        *[f"--allow-fs-read={v}" for v in (payload, wasm, shim, home)],
                        f"--allow-fs-write={home}", "--require", payload / "loopback-only.cjs",
                        "--require", shim, payload / "probe.mjs", home],
                       cwd=home, env=env, timeout=45, check=True)
        report = json.loads((home / "node.json").read_text())
        check_report(report)
        require(list(home.iterdir()) == [home / "node.json"], "unexpected on-disk state")
        return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Linux-only parity preflight, never reported as iOS")
    parser.add_argument("--node", type=Path, required=True)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--payload", type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(host_smoke(args.node.resolve(), args.source.resolve(), args.payload.resolve())))
