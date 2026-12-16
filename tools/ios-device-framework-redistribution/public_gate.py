# SPDX-License-Identifier: MIT
"""Offline review gate for a generic, unsigned NodeMobile framework; never uploads."""
import argparse
import collections
import hashlib
import json
import mmap
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import struct
import sys
import tempfile
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ios-device-framework-audit"))
from audit_device_framework import SOURCE, checked_tree, inspect, macho_versions, read_small
from prepare import digest, require, tree_hash

RECIPE_PATH = "tools/ios_framework_prepare.sh"
PROJECT_PATH = "tools/ios-framework/NodeMobile.xcodeproj/project.pbxproj"
BASE_NOTICE_FILES = ("LICENSE", "MOBILE-LICENSE", "MOBILE-NOTICE.md", "deps/polywasm/LICENSE.md")
ARCHIVE_ROOTS = {
    "abseil": "deps/v8/third_party/abseil-cpp", "ada": "deps/ada", "brotli": "deps/brotli", "cares": "deps/cares",
    "histogram": "deps/histogram", "llhttp": "deps/llhttp", "merve": "deps/merve", "nbytes": "deps/nbytes",
    "ncrypto": "deps/ncrypto", "ncrypto_engine": "deps/ncrypto", "nghttp2": "deps/nghttp2", "node": "src",
    "node_base": "src", "openssl": "deps/openssl", "simdjson": "deps/simdjson", "simdutf": "deps/v8/third_party/simdutf",
    "uv": "deps/uv", "uvwasi": "deps/uvwasi", "v8_base_without_compiler": "deps/v8", "v8_compiler": "deps/v8",
    "v8_libbase": "deps/v8", "v8_libplatform": "deps/v8", "v8_snapshot": "deps/v8", "v8_zlib": "deps/v8/third_party/zlib",
    "highway": "deps/v8/third_party/highway", "zlib": "deps/zlib", "zstd": "deps/zstd", "icudata": "deps/icu-small",
    "icui18n": "deps/icu-small", "icuucx": "deps/icu-small", "crdtp": "deps/v8/third_party/inspector_protocol",
    "sqlite": "deps/sqlite", "zlib_data_chunk_simd": "deps/zlib",
}
BUILTIN_ROOTS = ("lib", "deps/acorn", "deps/amaro", "deps/minimatch", "deps/undici", "deps/polywasm",
                 "deps/inspector_protocol", "deps/ngtcp2", "tools/ios-framework")
FRAMEWORK_MEMBERS = {"NodeMobile", "Info.plist", "Headers/NodeMobile.h", "Modules/module.modulemap"}
HEADER_SHA = "04b1819778f67d32ad09c77e6c946968c348c7b94ef1845f977c7ead51a8d96e"
INFO_KEYS = {"BuildMachineOSBuild", "CFBundleDevelopmentRegion", "CFBundleExecutable", "CFBundleIdentifier",
             "CFBundleInfoDictionaryVersion", "CFBundleName", "CFBundlePackageType", "CFBundleShortVersionString",
             "CFBundleVersion", "CFBundleSignature", "CFBundleSupportedPlatforms", "DTCompiler", "DTPlatformBuild",
             "DTPlatformName", "DTPlatformVersion", "DTSDKBuild", "DTSDKName", "DTXcode", "DTXcodeBuild",
             "MinimumOSVersion", "NSHumanReadableCopyright", "NSPrincipalClass", "UIRequiredDeviceCapabilities",
             "UIDeviceFamily"}
DYLIB_ALLOWED = {"/usr/lib/libSystem.B.dylib", "/usr/lib/libc++.1.dylib", "/usr/lib/libobjc.A.dylib",
                 "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
                 "/System/Library/Frameworks/Foundation.framework/Foundation",
                 "/System/Library/Frameworks/Security.framework/Security"}
DYLIB_REQUIRED = {"/usr/lib/libSystem.B.dylib", "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
                  "/System/Library/Frameworks/Security.framework/Security"}
MAP_HEADER = "# Object files:"
REVIEW_FORMAT = "grassbag/node-mobile-redistribution-review/1"
SHA = r"[a-f0-9]{64}"
FROZEN_NOTICE_INVENTORY = "d35e9428bd4056d1e9f8347f024a871c043f539b0a3004a43855faeb5f4736e6"


def canonical(data):
    return (json.dumps(data, indent=2, sort_keys=True, ensure_ascii=True) + "\n").encode("ascii")


def hash_bytes(data):
    return hashlib.sha256(data).hexdigest()


def license_name(name):
    return re.match(r"^(?:licen[cs]e|notice|copying|copyright|authors)(?:$|[._-])", name, re.I) is not None


def resolve_source_file(root, name):
    path = PurePosixPath(name)
    require(path.parts and not path.is_absolute() and "." not in path.parts and ".." not in path.parts and
            re.fullmatch(r"[A-Za-z0-9+_.\-/]+", name), "unsafe notice path")
    item = root / path
    require(not item.is_symlink() and item.is_file() and item.resolve(strict=True).is_relative_to(root), "invalid source notice")
    return item


def read_notice(file):
    # Preserve even an empty upstream notice entry in the inventory while still
    # bounding every read. The named license texts below must not be empty.
    require(file.stat().st_size <= 2 << 20, "upstream notice too large")
    with file.open("rb") as stream:
        data = stream.read((2 << 20) + 1)
    require(len(data) <= 2 << 20, "upstream notice too large")
    return data


def source_inventory(source):
    require(source.is_dir() and not source.is_symlink(), "expected staged frozen source directory")
    source = source.resolve()
    require(tree_hash(source) == SOURCE["stagedSourceSha256"], "staged source hash changed; cannot identify binary sources")
    script = (source / RECIPE_PATH).read_text()
    graph = (source / PROJECT_PATH).read_text()
    groups = {}
    for group in ("common", "full_only", "arm64_only"):
        matches = re.findall(rf"(?ms)^declare -a outputs_{group}=\(\n(.*?)^\)", script)
        require(len(matches) == 1, "review modified compiler archive declarations")
        groups[group] = re.findall(r'"(lib[A-Za-z0-9_]+\.a)"', matches[0])
    libs = [name for group in groups.values() for name in group]
    require(len(set(libs)) == len(libs) and set(libs) == {f"lib{key}.a" for key in ARCHIVE_ROOTS},
            "source archive list diverges from reviewed component roots")
    require("-all_load" in graph and all(f"bin/{name}" in graph for name in libs),
            "archive policy no longer matches the Xcode target")
    names = set(BASE_NOTICE_FILES)
    for rel in sorted(set(ARCHIVE_ROOTS.values()) | set(BUILTIN_ROOTS)):
        folder = source / rel
        require(folder.is_dir() and not folder.is_symlink(), f"missing reviewed source directory: {rel}")
        names.update(p.relative_to(source).as_posix() for p in folder.rglob("*") if p.is_file() and license_name(p.name))
    # SQLite's source itself contains the public-domain declaration; preserve
    # the precise source path/hash separate from the texts that are copied.
    sqlite = source / "deps/sqlite/sqlite3.c"
    with sqlite.open("rb") as f:
        declared = f.read(8192)
    require(b"disclaims copyright" in declared, "SQLite source declaration missing")
    notices = {}
    for name in sorted(names):
        content = read_notice(resolve_source_file(source, name))
        notices[name] = hash_bytes(content)
    for required in ("deps/nbytes/LICENSE", "deps/v8/third_party/abseil-cpp/LICENSE",
                     "deps/v8/third_party/highway/LICENSE", "deps/icu-small/LICENSE",
                     "deps/openssl/openssl/LICENSE.txt", "deps/v8/third_party/inspector_protocol/LICENSE", *BASE_NOTICE_FILES):
        require(required in notices and notices[required] != hash_bytes(b""), "required component notice missing or empty")
    return {"format": "grassbag/node-mobile-source-sbom-candidate/1", "source": SOURCE,
            "slice": "iphoneos-arm64", "flavor": "full", "jit": "disabled",
            "sourceProvenance": {"node": f"https://nodejs.org/dist/v{SOURCE['node']}/SHASUMS256.txt.asc",
                                 "recipe": f"https://github.com/fogtape/nodejs-mobile/tree/{SOURCE['recipe']}"},
            "recipeSha256": digest(source / RECIPE_PATH), "xcodeProjectSha256": digest(source / PROJECT_PATH),
            "archiveSourceRoots": {name: ARCHIVE_ROOTS[name[3:-2]] for name in libs},
            "builtinSourceNoticeRoots": list(BUILTIN_ROOTS),
            "upstreamDeclarationSourceSha256": {"deps/sqlite/sqlite3.c": digest(sqlite)},
            "notices": notices, "licenseReviewRequired": True}


def parse_link_map(raw, expected_archives, expected_image=None, expected_library_dir=None):
    lines = iter(raw.decode("utf-8", errors="strict").splitlines())
    path_line = next(lines, "")
    match = re.fullmatch(r"# Path: (/.+/NodeMobile\.framework/NodeMobile)", path_line)
    require(match is not None and next(lines, "") == "# Arch: arm64" and next(lines, "") == MAP_HEADER,
            "not an Xcode device link map for NodeMobile")
    if expected_image is not None:
        require(PurePosixPath(match[1]) == PurePosixPath(str(expected_image)), "link map records a different built image")
    objects, indices = collections.Counter(), set()
    direct = 0
    for line in lines:
        if line == "# Sections:":
            break
        item = re.fullmatch(r"\[\s*(\d+)\]\s+(.+)", line)
        require(item is not None, "unrecognized Xcode object entry")
        index, path = int(item[1]), item[2]
        require(index not in indices, "duplicate linker object id")
        indices.add(index)
        if index == 0:
            require(path == "linker synthesized", "unexpected synthesized linker record")
            continue
        compiled = re.fullmatch(r"(/.+/tools/ios-framework/bin/)(lib[A-Za-z0-9_]+\.a)\(([^/\\()]+\.o)\)", path)
        if compiled:
            require(compiled[2] in expected_archives, "unreviewed archive in actual linker inputs")
            if expected_library_dir is not None:
                require(PurePosixPath(compiled[1]) == PurePosixPath(str(expected_library_dir)),
                        "linker archive is from outside the frozen source build")
            objects[compiled[2]] += 1
        else:
            require(path.startswith("/") and PurePosixPath(path).name == "NodeMobile.o" and
                    "/NodeMobile.build/" in path, "unexpected direct linker object")
            direct += 1
    else:
        raise ValueError("link map missing object-table boundary")
    require(0 in indices and direct == 1 and set(objects) == set(expected_archives),
            "actual linked archives do not match the full pinned recipe")
    require(any(line == "# Symbols:" for line in lines), "link map missing symbol table")
    return dict(sorted(objects.items()))


def verify_binary(path):
    # Existing intake proves device vs simulator, semantic version markers,
    # generic arm64 and the correct LC_ID_DYLIB. Check additional release shape.
    macho_versions(path)
    with path.open("rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as data:
        count, = struct.unpack_from("<I", data, 16)
        offset, dylibs, runpaths = 32, set(), set()
        for _ in range(count):
            tag, size = struct.unpack_from("<2I", data, offset)
            require(tag not in (0x1D, 0x27), "code signature or DYLD environment cannot be packaged")
            if tag == 0x19:
                require(size >= 72 and data[offset+8:offset+24].rstrip(b"\0") not in {b"__DWARF", b"__LLVM"},
                        "unexpected debug/bitcode segment")
            if tag in (0xC, 0x80000018, 0x8000001F, 0x20, 0x80000023, 0x8000001C):
                start, = struct.unpack_from("<I", data, offset + 8)
                require(12 <= start < size, "invalid load command name")
                raw = data[offset+start:offset+size]
                require(b"\0" in raw, "unterminated load command name")
                name = raw.split(b"\0", 1)[0].decode("ascii")
                (runpaths if tag == 0x8000001C else dylibs).add(name)
            offset += size
        require(DYLIB_REQUIRED <= dylibs <= DYLIB_ALLOWED, "unreviewed/missing system dylib load")
        require(runpaths <= {"@executable_path/Frameworks", "@loader_path/Frameworks"}, "unreviewed runtime search path")
        for identifying in (b"@deepseek-ai/dsh", b"dev.grassbag", b"moduqishi/grassbag", b"embedded.mobileprovision"):
            require(data.find(identifying) == -1, "unexpected application/runtime material in engine-only binary")
    return sorted(dylibs)


def verify_framework_tree(framework):
    checked_tree(framework, 512 << 20)
    names = {p.relative_to(framework).as_posix() for p in framework.rglob("*") if p.is_file()}
    dirs = {p.relative_to(framework).as_posix() for p in framework.rglob("*") if p.is_dir()}
    require({"NodeMobile", "Info.plist", "Headers/NodeMobile.h"} <= names <= FRAMEWORK_MEMBERS and
            dirs <= {"Headers", "Modules"}, "only clean NodeMobile framework members may be packaged")
    info = plistlib.loads(read_small(framework / "Info.plist", 128 << 10))
    require(info.get("CFBundleIdentifier") == "com.janeasystems.NodeMobile" and
            set(info) <= INFO_KEYS,
            "unexpected application/signing metadata")
    if "Modules/module.modulemap" in names:
        spelling = " ".join(read_small(framework / "Modules/module.modulemap", 8 << 10).decode("ascii").split())
        require(spelling == 'framework module NodeMobile { umbrella header "NodeMobile.h" export * module * { export * } }',
                "module map differs from the standalone NodeMobile umbrella shape")
    return verify_binary(framework / "NodeMobile")


def review(package, receipt_sha, source, link_map, review_path, review_sha):
    require(re.fullmatch(SHA, receipt_sha) and re.fullmatch(SHA, review_sha), "trusted review and receipt SHA-256 required")
    review_bytes = read_small(review_path, 32 << 10)
    require(hash_bytes(review_bytes) == review_sha, "independent review SHA-256 does not match")
    expected = json.loads(review_bytes)
    require(expected.get("format") == REVIEW_FORMAT and
            expected.get("licensesReviewedForActualImage") is True, "independent release/notice review is required")
    map_bytes = read_small(link_map, 150 << 20)
    require(expected.get("builderReceiptSha256") == receipt_sha and
            expected.get("actualLinkMapSha256") == hash_bytes(map_bytes), "independent review does not match inputs")
    intake = inspect(package, receipt_sha, "17.0")
    framework = package / "NodeMobile.framework"
    dylibs = verify_framework_tree(framework)
    sbom = source_inventory(source)
    sbom_sha = hash_bytes(canonical(sbom))
    require(expected.get("sourceNoticeInventorySha256") == sbom_sha, "independent review does not match exact notice inventory")
    archives = parse_link_map(map_bytes, sbom["archiveSourceRoots"])
    require(expected.get("expectedDylibs") == dylibs and expected.get("expectedArchiveObjectCounts") == archives and
            expected.get("binarySha256") == intake["binarySha256"], "image or linker inputs disagree with recorded review")
    return {"check": "framework-only-redistribution-inputs-reviewed", "ready": False, "uploaded": False,
            "frameworkSha256": intake["frameworkSha256"], "frameworkBinarySha256": intake["binarySha256"],
            "receiptSha256": receipt_sha, "linkMapSha256": expected["actualLinkMapSha256"],
            "sourceNoticeInventorySha256": sbom_sha, "independentReviewSha256": review_sha,
            "archives": archives, "appleSystemDylibReferences": dylibs}, sbom


def hosted_inventory(source):
    """Confirm the exact pre-reviewed source and original notice texts before compiling."""
    published = read_small(Path(__file__).with_name("source-sbom.json"), 256 << 10)
    require(hash_bytes(published) == FROZEN_NOTICE_INVENTORY, "staged source notice policy was not reviewed")
    snapshot = source_inventory(source)
    require(canonical(snapshot) == published, "source or its redistribution notices differ from the reviewed candidate")
    return snapshot


def package_hosted(output, package, source, image_before_move, raw_link_map, receipt_sha, link_proof, inventory):
    """Cross-check the private build outputs in the same clean, hosted runner."""
    require(hash_bytes(canonical(inventory)) == FROZEN_NOTICE_INVENTORY, "reviewed source candidate drifted")
    before = inspect(package, receipt_sha, "17.0")
    require(link_proof.get("check") == "unsigned-link-only" and link_proof.get("ready") is False and
            link_proof.get("binarySha256") == before["binarySha256"] and
            re.fullmatch(SHA, link_proof.get("probeSha256", "")), "a true verified _node_start link is required")
    framework = package / "NodeMobile.framework"
    dylibs = verify_framework_tree(framework)
    template = source / "tools/ios-framework/NodeMobile"
    require(digest(template / "NodeMobile.h") == HEADER_SHA == digest(framework / "Headers/NodeMobile.h"),
            "public header differs from the frozen upstream header")
    installed_info = plistlib.loads(read_small(framework / "Info.plist", 128 << 10))
    base_info = plistlib.loads(read_small(template / "Info.plist", 128 << 10))
    require(installed_info.get("NSHumanReadableCopyright") == base_info.get("NSHumanReadableCopyright"),
            "upstream copyright was changed")
    mapping = read_small(raw_link_map, 150 << 20)
    archives = parse_link_map(mapping, inventory["archiveSourceRoots"], image_before_move, source / "tools/ios-framework/bin")
    receipt = json.loads(read_small(package / "receipt.json", 32 << 10))
    report = {"check": "framework-only-redistribution-inputs-reviewed", "ready": False,
              "frameworkSha256": before["frameworkSha256"], "frameworkBinarySha256": before["binarySha256"],
              "receiptSha256": receipt_sha, "linkMapSha256": hash_bytes(mapping),
              "sourceNoticeInventorySha256": FROZEN_NOTICE_INVENTORY, "archives": archives,
              "appleSystemDylibReferences": dylibs, "unsignedProbeSha256": link_proof["probeSha256"],
              "upstreamPublicHeaderSha256": HEADER_SHA,
              "imageRuntime": {"platform": "iphoneos", "architecture": "arm64", "minimumOS": before["minimumOS"],
                               "sdk": before["iphoneosSdk"]},
              "build": receipt["build"], "noticeFiles": len(inventory["notices"])}
    emit(output, framework, source, report, inventory)
    return {**report, "publicZipSha256": digest(output)}


def emit(output, framework, source, report, inventory):
    require(output.suffix == ".zip" and not output.exists() and not output.is_symlink(), "fresh .zip output required")
    require(checked_tree(framework, 512 << 20) == report["frameworkSha256"], "framework changed before archive staging")
    with tempfile.TemporaryDirectory(prefix="engine-archive-review-", dir=output.parent) as work:
        candidate = Path(work) / "node-mobile-framework.zip"
        # Stage only the reviewed file set; never include logs, raw link map, app,
        # deployment credentials, dSYM, source tree, or builder/home path metadata.
        with zipfile.ZipFile(candidate, mode="x", compression=zipfile.ZIP_DEFLATED) as archive:
            recorded = bytearray()
            for name in sorted(FRAMEWORK_MEMBERS):
                f = framework / name
                if f.is_file():
                    require(not f.is_symlink(), "nonregular framework ZIP entry")
                    executable = bool(f.stat().st_mode & 0o111)
                    require(executable == (name == "NodeMobile"), "unexpected framework entry permissions")
                    entry = zipfile.ZipInfo("NodeMobile.framework/" + name)
                    entry.create_system = 3
                    entry.external_attr = (0o100755 if executable else 0o100644) << 16
                    entry.compress_type = zipfile.ZIP_DEFLATED
                    count, h = 0, hashlib.sha256()
                    with f.open("rb") as src, archive.open(entry, "w") as dest:
                        while chunk := src.read(1 << 20):
                            count += len(chunk)
                            require(count <= 512 << 20, "framework ZIP entry exceeded expected bound")
                            h.update(chunk)
                            dest.write(chunk)
                    recorded.extend(f"{h.hexdigest()} {'x' if executable else '-'} {name}\n".encode())
            require(hash_bytes(recorded) == report["frameworkSha256"], "framework archive contents drifted during write")
            for name, sha in inventory["notices"].items():
                raw = read_notice(resolve_source_file(source, name))
                require(hash_bytes(raw) == sha, "source notice changed")
                archive.writestr("notices/" + name, raw)
            archive.writestr("source-sbom.json", canonical(inventory))
            archive.writestr("redistribution-proof.json", canonical(report))
        os.link(candidate, output)  # atomic same-directory publication, never overwrites an existing file


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_subparsers(dest="mode", required=True)
    inv = group.add_parser("inventory", help="produce source-only review candidate as JSON, no binary required")
    inv.add_argument("--source", type=Path, required=True)
    gate = group.add_parser("review", help="check independently reviewed true binary plus Xcode link map")
    gate.add_argument("--source", type=Path, required=True)
    gate.add_argument("--input", type=Path, required=True)
    gate.add_argument("--receipt-sha256", required=True)
    gate.add_argument("--link-map", type=Path, required=True)
    gate.add_argument("--review", type=Path, required=True)
    gate.add_argument("--review-sha256", required=True)
    gate.add_argument("--emit-zip", type=Path, help="local only; use after user authorizes this public scope")
    args = parser.parse_args()
    try:
        if args.mode == "inventory":
            sys.stdout.buffer.write(canonical(source_inventory(args.source)))
            return
        report, inventory = review(args.input, args.receipt_sha256, args.source, args.link_map,
                                   args.review, args.review_sha256)
        if args.emit_zip:
            emit(args.emit_zip, args.input / "NodeMobile.framework", args.source.resolve(strict=True), report, inventory)
        sys.stdout.buffer.write(canonical(report))
    except (OSError, ValueError, KeyError, TypeError, struct.error) as exc:
        parser.exit(1, f"Redistribution gate refused: {exc}\n")


if __name__ == "__main__":
    main()
