# SPDX-FileCopyrightText: 2026 moduqishi
# SPDX-License-Identifier: MIT
"""Construct a pinned, non-shipping iOS Node/DSH QA tree. Python 3.12+."""
from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PIN = json.loads((HERE / "fixture-lock.json").read_text())
MIB = 1 << 20


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def digest(path, algorithm="sha256"):
    with path.open("rb") as source:
        return hashlib.file_digest(source, algorithm).hexdigest()


def tree_hash(root):
    # Stable across APFS/Linux and temporary directories. Include executable bits.
    h = hashlib.sha256()
    for file in sorted(root.rglob("*"), key=lambda p: p.relative_to(root).as_posix()):
        require(not file.is_symlink(), "unexpected link in stage")
        if file.is_file():
            rel = file.relative_to(root).as_posix()
            mode = "x" if file.stat().st_mode & 0o111 else "-"
            h.update(f"{digest(file)} {mode} {rel}\n".encode())
    return h.hexdigest()


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_):
        raise ValueError("redirect refused for locked dependency")


def acquire(cache, name, url, expected, *, fetch=False, algorithm="sha256", limit=64 * MIB):
    """Only caller-constructed, fixed HTTPS origins. A bad existing pin never self-heals."""
    path = cache / name
    require(path.name == name and not path.is_symlink(), "invalid cache entry")
    if not path.exists():
        require(fetch, f"{name} missing from offline cache (acquire with --fetch)")
        with tempfile.TemporaryDirectory(dir=cache) as scratch:
            pending = Path(scratch) / "asset"
            opener = urllib.request.build_opener(NoRedirect())
            with opener.open(url, timeout=60) as response, pending.open("xb") as out:
                require(response.status == 200, "unexpected response status")
                while block := response.read(256 * 1024):
                    require(out.tell() + len(block) <= limit, "asset exceeds byte limit")
                    out.write(block)
            require(digest(pending, algorithm) == expected, f"digest mismatch: {name}")
            os.replace(pending, path)
    require(path.is_file() and path.stat().st_size <= limit, f"invalid asset: {name}")
    require(digest(path, algorithm) == expected, f"digest mismatch: {name}")
    return path


def unpack(archive, dest, prefix, limit, accept=lambda p: True):
    """No special files, duplicate regular files, links, or path traversal."""
    size = 0
    with tarfile.open(archive, mode="r|*") as src:
        for item in src:
            name = PurePosixPath(item.name)
            require(not name.is_absolute() and ".." not in name.parts and "\\" not in item.name
                    and name.parts[0] == prefix, "unsafe member path")
            require(item.isdir() or item.isfile(), "non-regular archive member")
            if item.isdir():
                continue
            size += item.size
            require(size <= limit, "uncompressed payload exceeds byte limit")
            rel = name.relative_to(prefix)
            if not accept(rel):
                continue
            target = dest / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            with src.extractfile(item) as data, target.open("xb") as out:
                shutil.copyfileobj(data, out)
            target.chmod(0o755 if item.mode & 0o111 else 0o644)


def dsh_packages():
    lock = ROOT / "runtime/pins" / f"dsh-{PIN['dsh']}.package-lock.json"
    require(digest(lock) == PIN["dshLockSha256"], "DSH npm pin changed; re-review iOS closure")
    packages = json.loads(lock.read_text())["packages"]
    require(PIN["packages"] == sorted(set(PIN["packages"])), "duplicate package")
    for name in PIN["packages"]:
        require(re.fullmatch(r"(?:@deepseek-ai/)?[a-z0-9-]+", name), "invalid package name")
        entry = packages[f"node_modules/{name}"]
        version = entry["version"]
        require(re.fullmatch(r"\d+\.\d+\.\d+(?:-rc\.\d+)?", version), "unlocked dependency")
        filename = name.split("/")[-1] + "-" + version + ".tgz"
        origin = f"https://registry.npmjs.org/{name}/-/{filename}"
        require(entry["resolved"] == origin, "unapproved registry")
        require(entry["license"] in ("MIT", "ISC"), f"check license for {name}")
        algorithm, encoded = entry["integrity"].split("-", 1)
        expected = base64.b64decode(encoded, validate=True)
        require(algorithm == "sha512" and len(expected) == 64, "npm checksum must be sha512")
        yield name, entry, filename, origin, expected.hex()


def fixture(cache, dest, fetch=False):
    modules = dest / "node-core/node_modules"

    def stage(package):
        name, entry, filename, url, expected = package
        source = acquire(cache, filename, url, expected, fetch=fetch, algorithm="sha512", limit=16 * MIB)
        folder = modules / name

        def select(rel):
            # The CLI is deliberately not shipped or executed. Only its public contract is needed.
            if rel.name.lower().startswith(("license", "notice", "copyright")):
                return True
            if name == "@deepseek-ai/dsh":
                return str(rel) == "package.json"
            return rel.suffix in (".js", ".mjs", ".cjs", ".json")

        unpack(source, folder, "package", 32 * MIB, select)
        meta = json.loads((folder / "package.json").read_text())
        require(meta["name"] == name and meta["version"] == entry["version"] and
                meta["license"] == entry["license"], f"npm manifest mismatch: {name}")
        require(any(f.name.lower().startswith("license") for f in folder.iterdir()),
                f"license missing: {name}")
        if name == "@deepseek-ai/dsh":
            require(meta["version"] == PIN["dsh"] and meta["engines"]["node"] == PIN["nodeRange"],
                    "DSH engine contract changed")

    packages = list(dsh_packages())
    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(stage, packages))
    (modules.parent / "package.json").write_text('{"private":true,"type":"module"}\n')
    shutil.copyfile(ROOT / "packages/dsh-gbridge/test/dsh-test-context.mjs", dest / "public-dsh-context.mjs")
    shutil.copyfile(ROOT / "scripts/dsh-compat/loopback-only.cjs", dest / "loopback-only.cjs")
    for f in (HERE / "fixture").glob("*.mjs"):
        shutil.copyfile(f, dest / f.name)
    shutil.copyfile(HERE / "fixture-lock.json", dest / "fixture-lock.json")
    return {"packages": len(packages), "dsh": PIN["dsh"], "payloadSha256": tree_hash(dest)}


def mobile(cache, dest, fetch=False):
    version, revision = PIN["node"], PIN["recipe"]
    require(re.fullmatch(r"\d+\.\d+\.\d+", version) and re.fullmatch(r"[a-f0-9]{40}", revision),
            "invalid node source pin")
    filename = f"node-v{version}.tar.xz"
    source = acquire(cache, filename, f"https://nodejs.org/dist/v{version}/{filename}",
                     PIN["sourceSha256"], fetch=fetch)
    recipe = acquire(cache, "recipe.tgz", f"https://codeload.github.com/fogtape/nodejs-mobile/tar.gz/{revision}",
                     PIN["recipeSha256"], fetch=fetch, limit=2 * MIB)
    unpack(source, dest, f"node-v{version}", 800 * MIB)
    header = dest / "src/node_version.h"
    upstream = header.read_text()
    parts = ("MAJOR", "MINOR", "PATCH")
    for key, val in zip(parts, version.split("."), strict=True):
        require(re.search(rf"^#define NODE_{key}_VERSION\s+{val}$", upstream, re.M), "wrong Node source")
    with tempfile.TemporaryDirectory(dir=dest.parent) as temp:
        root = Path(temp)
        unpack(recipe, root, "nodejs-mobile-" + revision, 4 * MIB)
        patch_dir = root / "patches"
        # Drop fork CI, docs and test patches, never execute the fork's checkout/publish actions.
        patches = [name for name in (patch_dir / "series").read_text().splitlines()
                   if not name.startswith(("test-", "ci-", "doc-"))]
        require(len(patches) == 16, "unexpected mobile patch count")
        for name in patches:
            require(Path(name).name == name and name.endswith(".patch"), "invalid patch name")
            # No 3-way merges or fuzz. Avoid applying against an enclosing repo index.
            subprocess.run(["git", "apply", "--whitespace=error", str(patch_dir / name)],
                           cwd=dest, env={"PATH": os.environ["PATH"], "GIT_CEILING_DIRECTORIES": str(dest.parent),
                                         "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}, check=True)
        require(header.read_text() == upstream, "mobile recipe modified official Node version")
        require("--ios-simulator" in (dest / "configure.py").read_text(), "mobile patches skipped")
        for rel in ("tools/ios-framework", "tools/ios_framework_prepare.sh",
                    "deps/polywasm", "src/node_mobile_version.h"):
            src = root / "mobile-src" / rel
            if src.is_dir():
                shutil.copytree(src, dest / rel)
            else:
                shutil.copy2(src, dest / rel)
        shutil.copyfile(root / "LICENSE", dest / "MOBILE-LICENSE")
        shutil.copyfile(root / "NOTICE.md", dest / "MOBILE-NOTICE.md")

    # Only the downstream build metadata follows the *real* base header. Do not
    # patch NODE_VERSION, process.version, process.versions.node or the DSH range.
    path = dest / "src/node_mobile_version.h"
    data = path.read_text()
    for key, val in zip(parts, version.split("."), strict=True):
        data, count = re.subn(rf"^#define NODE_MOBILE_{key}_VERSION \d+$",
                              f"#define NODE_MOBILE_{key}_VERSION {val}", data, flags=re.M)
        require(count == 1, "mobile metadata format changed")
    path.write_text(data)
    # Force unsigned output for both framework builds. Keep compiler cache and
    # build products in the per-job scratch directory.
    path = dest / "tools/ios_framework_prepare.sh"
    data = path.read_text()
    require(data.count("xcodebuild build ") == 2, "unexpected Xcode invocation")
    path.write_text(data.replace("xcodebuild build ", "xcodebuild build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO "))
    fingerprint = tree_hash(dest)
    require(fingerprint == PIN["stagedSourceSha256"], "NodeMobile source tree drift")
    return {"node": version, "patches": len(patches), "sourceTreeSha256": fingerprint}


def prepare(part, cache, out, fetch=False):
    require(not out.exists() and not out.is_symlink(), "output already exists")
    out.parent.mkdir(parents=True, exist_ok=True)
    if fetch:
        cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as temp:
        dest = Path(temp) / "stage"
        dest.mkdir()
        report = {"mobile": mobile, "fixture": fixture}[part](cache, dest, fetch)
        dest.rename(out)
        return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("part", choices=("mobile", "fixture"))
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--fetch", action="store_true", help="allow only immutable SHA-pinned HTTPS inputs")
    args = parser.parse_args()
    print(json.dumps(prepare(args.part, args.cache.absolute(), args.out.absolute(), args.fetch)))
