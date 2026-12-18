"""Offline lock validation and no-export verification of a reviewed future runtime."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tarfile
import tempfile
from urllib.error import HTTPError
from urllib.request import HTTPRedirectHandler, Request, build_opener


LOCK = Path("runtime/ios-runtime-lock.json")
REVIEW = Path(".github/ios-runtime/reviewed-build.json")
BUILDER = Path("runtime/scripts/build-ios-runtime-bundle.sh")
REPO = "moduqishi/grassbag"
REPO_ID = "1469992215"
R1 = {
    "baseRootfs": (3918377, "bbb260052d88a088a853dc00b447eb4abd17d39693caef50f210d2e91525a437"),
    "engineInit": (141586929, "772f44dd409f367e3bf9f300e4fde6bf5ba182acaa7fb3b332d0028abf351753"),
}
PAYLOADS = {"baseRootfs": "ios-alpine-arm64.gbag", "engineInit": "ios-engine-init.gbag"}
SUM = r"[0-9a-f]{64}"
VERSION = r"[0-9]+\.[0-9]+\.[0-9]+"
MAX_PAYLOAD = 512 * 1024 * 1024


class ValidationError(ValueError):
    """Validation failure carrying only a hardcoded ASCII reason constant."""

    def __init__(self, reason, details=()):
        super().__init__(reason)
        self.reason = reason
        self.details = tuple(details)


def require(condition, reason):
    if not condition:
        raise ValidationError(reason)


def fields_unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "duplicate metadata field")
        result[key] = value
    return result


def read_json(path):
    require(not path.is_symlink() and path.is_file() and path.stat().st_size <= 1024 * 1024,
            "metadata missing or not a bounded regular file")
    raw = path.read_bytes()
    return json.loads(raw, object_pairs_hook=fields_unique), hashlib.sha256(raw).hexdigest()


def validate_lock(lock):
    for key, value in {"schemaVersion": 4, "platform": "ios", "arch": "arm64",
                       "githubRepo": REPO, "engineInstallPolicy": "fresh-only"}.items():
        require(lock.get(key) == value, "unexpected runtime lock policy")
    tag = re.fullmatch(r"ios-runtime-arm64-r([1-9][0-9]{0,5})", lock["runtimeTag"])
    require(tag is not None, "invalid immutable runtime tag")
    revision = int(tag[1])
    for key in ("alpineVersion", "nodeVersion"):
        require(re.fullmatch(VERSION, lock[key]), "invalid pinned component version")
    dsh = lock["dshVersion"]
    require(re.fullmatch(VERSION + r"(?:-[a-z0-9]+(?:\.[0-9]+)*)?", dsh)
            and lock["dshSpec"] == "@deepseek-ai/dsh@" + dsh, "DSH version must be pinned")
    require(isinstance(lock["containerVersion"], str) and lock["containerVersion"], "missing container version")
    require(set(lock["artifacts"]) == set(PAYLOADS), "unexpected runtime payloads")
    for key, filename in PAYLOADS.items():
        record = lock["artifacts"][key]
        size, digest = record["bytes"], record["sha256"]
        require(record["filename"] == filename and type(size) is int and 0 < size <= MAX_PAYLOAD
                and re.fullmatch(SUM, digest), "invalid runtime payload pin")
        if revision == 1:
            require((size, digest) == R1[key], "immutable r1 lock metadata changed")
        else:
            require(digest not in {pin[1] for pin in R1.values()}, "future tag cannot reuse r1 payloads")
    return revision


def allow_build(lock, lock_sha, review, environment, checkout_sha):
    require(validate_lock(lock) > 1, "r1 is blocked; metadata validation only")
    require(all(environment.get(k) == v for k, v in {
        "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/heads/main",
        "GITHUB_REPOSITORY": REPO, "GITHUB_REPOSITORY_ID": REPO_ID, "GITHUB_RUN_ATTEMPT": "1",
    }.items()), "unexpected build context")
    require(re.fullmatch(r"[0-9a-f]{40}", checkout_sha)
            and checkout_sha == environment.get("GITHUB_SHA")
            and checkout_sha == environment.get("IOS_RUNTIME_REVIEWED_BUILD_COMMIT"),
            "working commit does not match the separately approved commit")
    require(set(review) == {"runtimeTag", "lockSha256", "alpineArchiveSha256", "npmLockSha256"}
            and review["lockSha256"] == lock_sha and review["runtimeTag"] == lock["runtimeTag"]
            and all(re.fullmatch(SUM, review[k]) for k in
                    ("lockSha256", "alpineArchiveSha256", "npmLockSha256")),
            "reviewed recipe is missing or does not match the new runtime lock")


def inspect_regular_file(path, bytes_max):
    require(not path.is_symlink() and path.is_file(), "expected a regular file")
    with path.open("rb") as data:
        info = os.fstat(data.fileno())
        require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= bytes_max, "unexpected file size")
        return info.st_size, hashlib.file_digest(data, "sha256").hexdigest()


def exact_file(path, bytes_max, digest, size=None):
    actual_size, actual_digest = inspect_regular_file(path, bytes_max)
    require(size is None or actual_size == size, "unexpected file size")
    require(actual_digest == digest, "reviewed hash mismatch")


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def anonymous_get(url):
    return build_opener(NoRedirect()).open(Request(url, headers={"User-Agent": "GrassBag-validate-runtime"}),
                                           timeout=20)


def require_unused_tag(tag, get=anonymous_get):
    # Only check publicly visible state; this is NOT a publication/reservation check.
    for route in ("git/ref/tags/", "releases/tags/"):
        try:
            with get("https://api.github.com/repos/" + REPO + "/" + route + tag):
                raise ValidationError("runtime tag or release already exists")
        except HTTPError as error:
            try:
                require(error.code == 404, "could not confirm unused public runtime tag")
            finally:
                error.close()


def acquire_alpine(version, destination, digest, get=anonymous_get):
    archive = f"alpine-minirootfs-{version}-aarch64.tar.gz"
    url = f"https://dl-cdn.alpinelinux.org/alpine/v{version.rsplit('.', 1)[0]}/releases/aarch64/{archive}"
    with get(url) as response, destination.open("xb") as outfile:
        size = 0
        for block in iter(lambda: response.read(1024 * 1024), b""):
            size += len(block)
            require(size <= 64 * 1024 * 1024, "Alpine archive exceeds allowed size")
            outfile.write(block)
    exact_file(destination, 64 * 1024 * 1024, digest)


def _safe_tool_version(cmd, env=None):
    try:
        result = subprocess.run(
            cmd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            check=False,
            timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    if result.returncode != 0:
        return "unknown"
    first = (result.stdout or "").splitlines()
    if not first:
        return "unknown"
    token = first[0].strip()
    if token.startswith("Python "):
        token = token[len("Python "):].strip()
    if re.fullmatch(r"[0-9A-Za-z._+-]{1,32}", token):
        return token
    return "unknown"


def summarize_engine_archive(path):
    """Return a path-free, size-and-count-only summary of engineInit tar.gz contents."""
    dsh_gbridge_files = 0
    dsh_gbridge_bytes = 0
    node_modules_files = 0
    node_modules_bytes = 0
    package_json_bytes = None
    other_files = 0
    other_bytes = 0
    hardlinks = 0
    symlinks = 0
    total_members = 0
    try:
        with tarfile.open(path, "r:gz") as archive:
            for member in archive:
                total_members += 1
                rel = member.name[2:] if member.name.startswith("./") else member.name
                if member.isreg():
                    if rel.startswith("dsh-gbridge/"):
                        dsh_gbridge_files += 1
                        dsh_gbridge_bytes += member.size
                    elif rel.startswith("node_modules/"):
                        node_modules_files += 1
                        node_modules_bytes += member.size
                    elif rel == "package.json":
                        package_json_bytes = member.size
                    else:
                        other_files += 1
                        other_bytes += member.size
                elif member.islnk():
                    hardlinks += 1
                elif member.issym():
                    symlinks += 1
    except (tarfile.TarError, OSError, EOFError):
        return "engineInit_summary: unreadable_archive=true"
    pkg_repr = "missing" if package_json_bytes is None else str(package_json_bytes)
    return (
        f"engineInit_summary: dsh_gbridge_files={dsh_gbridge_files} "
        f"dsh_gbridge_bytes={dsh_gbridge_bytes} "
        f"node_modules_files={node_modules_files} "
        f"node_modules_bytes={node_modules_bytes} "
        f"package_json_bytes={pkg_repr} "
        f"other_files={other_files} other_bytes={other_bytes} "
        f"hardlinks={hardlinks} symlinks={symlinks} "
        f"total_members={total_members}"
    )


def verified_output(directory, lock, env=None):
    require({item.name for item in directory.iterdir()} == {"runtime-manifest.json", *PAYLOADS.values()},
            "unexpected candidate output files")
    manifest, _ = read_json(directory / "runtime-manifest.json")
    for key in ("schemaVersion", "runtimeTag", "platform", "arch", "githubRepo", "containerVersion",
                "nodeVersion", "dshVersion", "dshSpec", "engineInstallPolicy"):
        require(manifest.get(key) == lock[key], "candidate metadata does not match reviewed lock")
    require(manifest.get("delivery") == "bundled"
            and isinstance(manifest.get("artifacts"), dict)
            and set(manifest["artifacts"]) == set(PAYLOADS),
            "unexpected candidate manifest")
    payload_mismatches = []
    manifest_mismatches = []
    for key, name in PAYLOADS.items():
        entry = lock["artifacts"][key]
        reported = manifest["artifacts"][key]
        require(isinstance(reported, dict), "unexpected candidate manifest")
        require(reported.get("filename") == entry["filename"], "candidate manifest hash differs")
        actual_size, actual_digest = inspect_regular_file(directory / name, MAX_PAYLOAD)
        manifest_matches = (
            type(reported.get("bytes")) is int
            and reported.get("bytes") == entry["bytes"]
            and reported.get("sha256") == entry["sha256"]
        )
        file_matches = actual_size == entry["bytes"] and actual_digest == entry["sha256"]
        if not file_matches or not manifest_matches:
            detail = (
                f"{key}: actual_bytes={actual_size} expected_bytes={entry['bytes']} "
                f"actual_sha256={actual_digest} expected_sha256={entry['sha256']}"
            )
            if not file_matches:
                payload_mismatches.append(detail)
                if key == "engineInit":
                    payload_mismatches.append(summarize_engine_archive(directory / name))
                    node_ver = _safe_tool_version(["node", "--version"], env=env)
                    npm_ver = _safe_tool_version(["npm", "--version"], env=env)
                    py_ver = _safe_tool_version(["python3", "--version"], env=env)
                    payload_mismatches.append(
                        f"engineInit_toolchain: node={node_ver} npm={npm_ver} python3={py_ver}"
                    )
            else:
                manifest_mismatches.append(detail)
    if payload_mismatches:
        raise ValidationError("candidate payload mismatch", payload_mismatches + manifest_mismatches)
    if manifest_mismatches:
        raise ValidationError("candidate manifest hash differs", manifest_mismatches)


def build(lock, review, runner_temp, base_env, on_substage=None):
    def mark(name):
        if on_substage is not None:
            on_substage(name)

    mark("unused-tag")
    require_unused_tag(lock["runtimeTag"])
    # Never load a cache or .npmrc from another job or an external account.
    mark("staging-check")
    staging = Path("runtime/.staging")
    require(not staging.exists() and not staging.is_symlink(), "expected a fresh isolated checkout")
    alpine = lock["alpineVersion"]
    with tempfile.TemporaryDirectory(prefix="gb-runtime-ci-", dir=runner_temp) as name:
        work = Path(name)
        output = work / "payloads"
        home = work / "home"
        home.mkdir()
        stage_downloads = staging / "dl"
        stage_downloads.mkdir(parents=True, exist_ok=False)
        mark("acquire-alpine")
        acquire_alpine(alpine, stage_downloads / f"alpine-minirootfs-{alpine}-aarch64.tar.gz",
                       review["alpineArchiveSha256"])
        env = {"PATH": base_env["PATH"], "HOME": str(home), "TMPDIR": str(work), "LC_ALL": "C",
               "NPM_CONFIG_USERCONFIG": "/dev/null",
               "NPM_CONFIG_GLOBALCONFIG": str(home / "empty-global.npmrc"),
               "NPM_CONFIG_CACHE": str(home / "npm"), "CURL_HOME": str(home)}
        # The existing builder uses this preverified Alpine file, the pinned npm lock and npm ci.
        # Do not stream dependency logs, path names or archive contents to this public run.
        mark("node-version")
        node = subprocess.run(["node", "--version"], env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, text=True, check=True, timeout=10)
        require(node.stdout.strip() == "v" + lock["nodeVersion"], "incorrect Node.js version")
        mark("builder-script")
        subprocess.run(["bash", str(BUILDER), "--full", "--payloads-only", "--fetch", "--out", str(output)],
                       env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1200)
        mark("verify-output")
        verified_output(output, lock, env=env)
    print("Candidate matches reviewed hashes. No output exported or published.")


def format_failure(stage, substage, error):
    parts = []
    if substage is not None:
        parts.append(f"substage={substage}")
    details = ()
    if isinstance(error, subprocess.CalledProcessError):
        parts.append(f"exit={int(error.returncode)}")
    elif isinstance(error, subprocess.TimeoutExpired):
        parts.append("error=timeout")
    elif isinstance(error, subprocess.SubprocessError):
        parts.append("error=subprocess")
    elif isinstance(error, ValidationError):
        parts.append(f"reason={error.reason}")
        details = error.details
    elif isinstance(error, json.JSONDecodeError):
        parts.append("reason=invalid metadata json")
    elif isinstance(error, ValueError):
        parts.append("reason=invalid value")
    elif isinstance(error, HTTPError):
        parts.append("error=http")
    elif isinstance(error, OSError):
        parts.append("error=os")
    elif isinstance(error, KeyError):
        parts.append("error=key")
    elif isinstance(error, TypeError):
        parts.append("error=type")
    elif isinstance(error, AttributeError):
        parts.append("error=attribute")
    else:
        parts.append("error=unknown")
    message = f"Runtime verification stopped at {stage}"
    if parts:
        message += f" ({', '.join(parts)})"
    message += ". Nothing published.\n"
    if details:
        message += "".join(line + "\n" for line in details)
    return message


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("validate", "preflight", "build"))
    args = parser.parse_args()
    stage = "lock"
    substage = None

    def set_substage(name):
        nonlocal substage
        substage = name

    try:
        lock, lock_sha = read_json(LOCK)
        revision = validate_lock(lock)
        if args.mode == "validate":
            print("r1: blocked from build or publication; lock metadata only." if revision == 1
                  else "Lock metadata valid. No build or publication performed.")
            return
        stage = "future approval"
        require(revision > 1, "r1 blocked")
        checkout = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True, timeout=10).strip()
        review, _ = read_json(REVIEW)
        allow_build(lock, lock_sha, review, os.environ, checkout)
        stage = "pinned npm lock"
        npm_lock = Path("runtime/pins") / f"dsh-{lock['dshVersion']}.package-lock.json"
        exact_file(npm_lock, 8 * 1024 * 1024, review["npmLockSha256"])
        if args.mode == "preflight":
            with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="ascii") as output:
                output.write("node=" + lock["nodeVersion"] + "\n")
            print("Approved future recipe and committed lock match. No build performed.")
            return
        stage = "ephemeral build"
        build(lock, review, os.environ["RUNNER_TEMP"], os.environ, on_substage=set_substage)
    except (ValueError, OSError, KeyError, TypeError, AttributeError, subprocess.SubprocessError) as error:
        parser.exit(1, format_failure(stage, substage, error))


if __name__ == "__main__":
    main()
