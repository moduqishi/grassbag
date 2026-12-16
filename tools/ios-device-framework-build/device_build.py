# SPDX-License-Identifier: MIT
"""Offline, manually approved device-only NodeMobile builder. Plan mode is read-only."""
import argparse
import base64
import contextlib
import importlib.metadata
import json
import mmap
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import struct
import subprocess
import sys
import tarfile
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ios-device-framework-audit"))
from audit_device_framework import (DSH_NODE_RANGE, DSH_SRI, DSH_VERSION, FORMAT, SOURCE,
                                    checked_tree, macho_versions, semver_tuple)
from prepare import PIN, ROOT, acquire, digest, prepare, require, tree_hash

GIB = 1 << 30
START = 51 * GIB
RESERVE = 15 * GIB
COMPILE_TIMEOUT = 240 * 60
NOTICE_FILES = {"Node-LICENSE.txt": "LICENSE", "Mobile-LICENSE.txt": "MOBILE-LICENSE",
                "Mobile-NOTICE.md": "MOBILE-NOTICE.md", "Polywasm-LICENSE.md": "deps/polywasm/LICENSE.md"}
DSH_NAME = f"dsh-{DSH_VERSION}.tgz"
DSH_URL = f"https://registry.npmjs.org/@deepseek-ai/dsh/-/{DSH_NAME}"
FRAMEWORK = Path("out_ios_arm64/iphoneos-arm64/Release-iphoneos/NodeMobile.framework")


def free_bytes(volume, threshold):
    free = shutil.disk_usage(volume).free
    require(free >= threshold, f"{free / GIB:.2f} GiB free; {threshold // GIB} GiB required on the build volume")
    return free


def validate_cache(cache):
    require(cache.is_dir() and not cache.is_symlink(), "verified offline archive directory required")
    name = f"node-v{SOURCE['node']}.tar.xz"
    acquire(cache, name, f"https://nodejs.org/dist/v{SOURCE['node']}/{name}", SOURCE["sourceSha256"])
    acquire(cache, "recipe.tgz", f"https://codeload.github.com/fogtape/nodejs-mobile/tar.gz/{SOURCE['recipe']}",
            SOURCE["recipeSha256"], limit=2 << 20)
    sha512 = base64.b64decode(DSH_SRI.split("-", 1)[1], validate=True).hex()
    tarball = acquire(cache, DSH_NAME, DSH_URL, sha512, algorithm="sha512", limit=16 << 20)
    with tarfile.open(tarball, "r:gz") as tar:
        matches = [m for m in tar if m.name == "package/package.json"]
        require(len(matches) == 1 and matches[0].isfile() and 0 < matches[0].size <= 128 << 10,
                "bad DSH package manifest")
        with tar.extractfile(matches[0]) as file:
            meta = json.load(file)
    require((meta.get("name"), meta.get("version"), meta.get("license"), meta.get("engines", {}).get("node")) ==
            ("@deepseek-ai/dsh", DSH_VERSION, "MIT", DSH_NODE_RANGE), "reviewed DSH metadata changed")
    return {"node": SOURCE["node"], "dsh": DSH_VERSION, "purpose": "runtime-only; npm metadata, not a DSH payload"}


def tool(*cmd, env, cwd=None, timeout=20):
    return subprocess.check_output(cmd, encoding="utf-8", env=env, cwd=cwd, timeout=timeout).strip()


def get_environment(developer_directory):
    python_bin = Path(sys.executable).absolute().parent
    require((python_bin / "python3").is_file(), "approved build Python environment must expose python3")
    return {"PATH": f"{python_bin}:/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C",
            "PYTHONDONTWRITEBYTECODE": "1", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_OPTIONAL_LOCKS": "0",
            "NODEJS_MOBILE_FLAVOR": "full", "DEVELOPER_DIR": str(developer_directory)}


def preflight(scratch, developer_directory, xcode_build, sdk, deployment, env):
    require(platform.system() == "Darwin" and platform.machine() == "arm64", "Apple Silicon macOS required")
    free = free_bytes(scratch, START)
    require(developer_directory.is_absolute() and developer_directory.is_dir(), "explicit Xcode developer directory required")
    require(re.fullmatch(r"[A-Za-z0-9]{3,18}", xcode_build), "reviewed Xcode build ID required")
    require((1, 0, 0) <= semver_tuple(deployment) <= min(semver_tuple(sdk), (17, 0, 0)),
            "planned target not covered by the current link verifier or SDK")
    version_text = tool("/usr/bin/xcodebuild", "-version", env=env)
    found = re.findall(r"^Build version ([A-Za-z0-9]+)$", version_text, re.M)
    require(found == [xcode_build], "Xcode build mismatches reviewed ID")
    actual_sdk = tool("/usr/bin/xcrun", "--no-cache", "--sdk", "iphoneos", "--show-sdk-version", env=env)
    require(semver_tuple(actual_sdk) == semver_tuple(sdk), "iPhoneOS SDK mismatches reviewed version")
    return {"freeBytesBeforeStaging": free, "xcodeBuild": xcode_build, "iphoneosSdk": actual_sdk,
            "minimumFreeBytes": RESERVE, "slice": "iphoneos-arm64", "ready": False}


def compile_device(source, env):
    floor = free_bytes(source, RESERVE)
    start = time.monotonic()
    with (source.parent / "compile.log").open("xb") as log:
        # No external interpreter flags, SDK injection, simulator invocation or fallback to build-all.
        cmd = ["/bin/bash", "tools/ios_framework_prepare.sh", "arm64"]
        child = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                 cwd=source, env=env, start_new_session=True)
        try:
            last_tick = -1
            while child.poll() is None:
                free = free_bytes(source, RESERVE)
                floor = min(floor, free)
                elapsed = time.monotonic() - start
                remaining = COMPILE_TIMEOUT - elapsed
                require(remaining > 0, "device-only compile exceeded 240 minutes")
                tick = int(elapsed // 300)
                if tick != last_tick:
                    print(f"iphoneos compile: {int(elapsed)}s; {free / GIB:.2f} GiB free", file=sys.stderr, flush=True)
                    last_tick = tick
                try:
                    child.wait(timeout=min(5, remaining))
                except subprocess.TimeoutExpired:
                    continue
            if child.returncode:
                with (source.parent / "compile.log").open("rb") as report:
                    length = report.seek(0, os.SEEK_END)
                    report.seek(max(0, length - 8192))
                    for line in report.read(8192).decode(errors="replace").splitlines()[-12:]:
                        print("compiler: " + line[:500], file=sys.stderr)
                raise ValueError(f"device-only Node compiler failed ({child.returncode}); no candidate created")
            require(time.monotonic() - start <= COMPILE_TIMEOUT, "device-only compile exceeded 240 minutes")
            return min(floor, free_bytes(source, RESERVE))
        except BaseException:
            # Only the newly launched process group. No runner/system cleanup or retry.
            with contextlib.suppress(ProcessLookupError):
                os.killpg(child.pid, signal.SIGTERM)
            try:
                child.wait(timeout=15)
            except subprocess.TimeoutExpired:
                pass
            # A descendant can outlive the group leader; do not rely on poll() alone.
            with contextlib.suppress(ProcessLookupError):
                os.killpg(child.pid, signal.SIGKILL)
            child.wait(timeout=10)
            raise


def require_unsigned_framework(path):
    # Validate command bounds before walking exactly the same table for signature metadata.
    macho_versions(path)
    with path.open("rb") as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as data:
        require(data.find(b"node:sqlite") >= 0, "missing SQLite marker; full runtime is required")
        count, = struct.unpack_from("<I", data, 16)
        pos = 32
        for _ in range(count):
            tag, size = struct.unpack_from("<2I", data, pos)
            require(tag != 0x1D, "framework contains an LC_CODE_SIGNATURE; not removing or accepting it")
            pos += size


def make_receipt(source, package, revision, preflight_proof):
    product = source / FRAMEWORK
    tree_sha = checked_tree(product, 512 << 20)
    require(not any(p.name in {"_CodeSignature", "CodeResources", "embedded.mobileprovision"}
                    or p.name.endswith(".dSYM") for p in product.rglob("*")),
            "framework contains signing resources, a profile or debug symbols")
    require_unsigned_framework(product / "NodeMobile")
    # Move on the same volume; never make a second copy of the full framework.
    framework = package / "NodeMobile.framework"
    product.rename(framework)
    notices = package / "notices"
    notices.mkdir()
    sums = {}
    for name, rel in NOTICE_FILES.items():
        path = source / rel
        require(path.is_file() and not path.is_symlink(), "missing notice in exact staged source")
        shutil.copyfile(path, notices / name)
        sums[name] = digest(notices / name)
    data = {"format": FORMAT, "source": SOURCE,
            "targetDsh": {"version": DSH_VERSION, "nodeRange": DSH_NODE_RANGE, "npmIntegrity": DSH_SRI},
            "build": {"target": "iphoneos-arm64", "flavor": "full", "jit": "disabled", "sourceRevision": revision,
                      "xcodeBuild": preflight_proof["xcodeBuild"], "iphoneosSdk": preflight_proof["iphoneosSdk"]},
            "frameworkTreeSha256": tree_sha, "binarySha256": digest(framework / "NodeMobile"), "noticeSha256": sums}
    receipt = package / "receipt.json"
    receipt.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return digest(receipt)


def prepare_xcode_map(source, work, local_env):
    """Enable only Apple's linker-map reporting without editing pinned source."""
    xcconfig = work / "device-audit.xcconfig"
    link_map = work / "NodeMobile-link-map.txt"
    xcconfig.write_text(f"LD_GENERATE_MAP_FILE = YES\nLD_MAP_FILE_PATH = {link_map}\n", encoding="ascii")
    local_env["XCODE_XCCONFIG_FILE"] = str(xcconfig)
    settings = tool("/usr/bin/xcodebuild", "-project", "tools/ios-framework/NodeMobile.xcodeproj", "-target", "NodeMobile",
                    "-configuration", "Release", "-arch", "arm64", "-sdk", "iphoneos",
                    "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "-showBuildSettings",
                    env=local_env, cwd=source, timeout=90)
    lines = {line.strip() for line in settings.splitlines()}
    require({"LD_GENERATE_MAP_FILE = YES", f"LD_MAP_FILE_PATH = {link_map}", "CODE_SIGNING_ALLOWED = NO"} <= lines,
            "actual Xcode settings did not enable the frozen link map and unsigned mode")
    return link_map


def build(scratch, cache, revision, deployment, proof, env, public_zip=None):
    require(re.fullmatch(r"[a-f0-9]{40}", revision) and
            tool("/usr/bin/git", "rev-parse", "HEAD", cwd=ROOT, env=env) == revision and
            not tool("/usr/bin/git", "status", "--porcelain", "--untracked-files=all", cwd=ROOT, env=env),
            "compile requires the approved commit in a clean checkout")
    require(sys.prefix != sys.base_prefix and importlib.metadata.version("setuptools") == "82.0.1",
            "use approved isolated Python with the pinned build requirements")
    free_bytes(scratch, START)
    with tempfile.TemporaryDirectory(prefix="grassbag-iphoneos-", dir=scratch) as path:
        work = Path(path)
        home, temp, source, package = (work / n for n in ("home", "tmp", "node", "input"))
        for folder in (home, temp, package):
            folder.mkdir()
        local_env = dict(env, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(temp))
        tool("/usr/bin/xcrun", "--no-cache", "--sdk", "iphoneos", "clang",
             "-target", f"arm64-apple-ios{deployment}", "-fobjc-arc", "-fsyntax-only",
             str(ROOT / "tools/ios-runtime-qa/fixture/Probe.m"), env=local_env, cwd=work, timeout=55)
        prepare("mobile", cache, source, fetch=False)
        require(tree_hash(source) == PIN["stagedSourceSha256"], "staged source changed before compile")
        if public_zip is not None:
            sys.path.insert(0, str(ROOT / "tools/ios-device-framework-redistribution"))
            from public_gate import hosted_inventory, package_hosted
            license_inventory = hosted_inventory(source)
            link_map = prepare_xcode_map(source, work, local_env)
        built_image = source / FRAMEWORK / "NodeMobile"
        # The receipt's notices describe the input tree, not any files rewritten by the build.
        notice_before = {rel: digest(source / rel) for rel in NOTICE_FILES.values()}
        floor = compile_device(source, local_env)
        require(not (source / "out_ios_arm64-simulator").exists() and not (source / "out_ios").exists(),
                "unexpected simulator or multi-slice output")
        require(not any(digest(source / rel) != expected for rel, expected in notice_before.items()),
                "a pinned source notice was modified during the build")
        sha = make_receipt(source, package, revision, proof)
        # This is a builder self-check and not the external reviewer's trust decision.
        result = json.loads(tool(sys.executable, "-B", str(ROOT / "tools/ios-device-framework-audit/audit_device_framework.py"),
                                 "--input", str(package), "--reviewed-receipt-sha256", sha,
                                 "--qa-deployment-target", deployment, "--link-only",
                                 env=local_env, cwd=work, timeout=180))
        require(result.get("check") == "unsigned-link-only" and result.get("ready") is False,
                "new artifact did not pass the independent verifier code path")
        if public_zip is not None:
            result["publicAssessment"] = package_hosted(public_zip, package, source, built_image, link_map, sha,
                                                        result, license_inventory)
        floor = min(floor, free_bytes(scratch, RESERVE))
        published = Path(tempfile.mkdtemp(prefix="framework-candidate-", dir=scratch)) / "input"
        package.rename(published)
        return {**result, "inputDirectory": str(published), "builderReceiptSha256": sha,
                "minimumObservedFreeBytes": floor, "requiresIndependentReview": True}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scratch", type=Path, required=True, help="approved private build volume")
    parser.add_argument("--offline-cache", type=Path, required=True)
    parser.add_argument("--developer-dir", type=Path, required=True)
    parser.add_argument("--xcode-build", required=True)
    parser.add_argument("--iphoneos-sdk", required=True)
    parser.add_argument("--qa-deployment-target", required=True)
    parser.add_argument("--build-approved-revision", help="explicit opt-in; only after human approval of exact commit and builder")
    parser.add_argument("--public-output-zip", type=Path, help="fixed runner output only for the approved generic artifact job")
    args = parser.parse_args()
    try:
        # Reject a space before any Xcode subprocess; the locked Bash recipe requires a space-free build path.
        require(args.scratch.is_dir() and not args.scratch.is_symlink(), "existing real scratch directory required")
        scratch = args.scratch.resolve(strict=True)
        require(not any(c.isspace() for c in str(scratch)), "space-free build path required")
        if args.public_output_zip is not None:
            require(args.build_approved_revision is not None and os.environ.get("GITHUB_ACTIONS") == "true" and
                    os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted" and
                    os.environ.get("GITHUB_REPOSITORY") == "moduqishi/grassbag" and
                    os.environ.get("GITHUB_EVENT_NAME") == "workflow_dispatch" and
                    os.environ.get("GITHUB_REF") == "refs/heads/qa/ios-node24-device-rc3" and
                    os.environ.get("GITHUB_RUN_ATTEMPT") == "1" and os.environ.get("QA_PUBLIC_FRAMEWORK_ONLY") == "true" and
                    args.public_output_zip == Path(os.environ["RUNNER_TEMP"]).resolve(strict=True) /
                    "node-mobile-framework-public/NodeMobile-24.22.3-iphoneos-arm64.zip", "public archive path is not authorized")
        env = get_environment(args.developer_dir)
        proof = preflight(scratch, args.developer_dir, args.xcode_build, args.iphoneos_sdk, args.qa_deployment_target, env)
        pins = validate_cache(args.offline_cache)
        if args.build_approved_revision is not None:
            result = build(scratch, args.offline_cache, args.build_approved_revision, args.qa_deployment_target, proof, env,
                           public_zip=args.public_output_zip)
        else:
            result = {**proof, **pins, "check": "offline-plan-only", "compiled": False}
        print(json.dumps(result, sort_keys=True))
    except (ValueError, KeyError, OSError, importlib.metadata.PackageNotFoundError, tarfile.TarError,
            subprocess.SubprocessError) as exc:
        parser.exit(1, f"Device build denied: {exc}\n")


if __name__ == "__main__":
    main()
