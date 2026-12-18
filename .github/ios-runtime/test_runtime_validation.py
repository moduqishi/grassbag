"""Fixtures only. Never open a real runtime archive or access the network."""
from copy import deepcopy
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from urllib.error import HTTPError
from unittest.mock import patch

import runtime_validation as guard


APPROVED = "1" * 40
DATA = {"baseRootfs": b"synthetic base fixture", "engineInit": b"synthetic engine fixture"}


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def example():
    lock = {
        "schemaVersion": 4, "platform": "ios", "arch": "arm64", "githubRepo": guard.REPO,
        "runtimeTag": "ios-runtime-arm64-r2", "engineInstallPolicy": "fresh-only",
        "nodeVersion": "24.24.0", "alpineVersion": "3.99.1",
        "dshVersion": "1.99.0-rc.1", "dshSpec": "@deepseek-ai/dsh@1.99.0-rc.1",
        "containerVersion": "synthetic future release",
        "artifacts": {k: {"filename": name, "sha256": digest(DATA[k]), "bytes": len(DATA[k])}
                      for k, name in guard.PAYLOADS.items()},
    }
    lock_sha = digest(json.dumps(lock).encode())
    review = {"runtimeTag": lock["runtimeTag"], "lockSha256": lock_sha,
              "alpineArchiveSha256": digest(b"synthetic Alpine fixture"),
              "npmLockSha256": digest(b"synthetic npm lock")}
    env = {
        "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/heads/main",
        "GITHUB_REPOSITORY": guard.REPO, "GITHUB_REPOSITORY_ID": guard.REPO_ID,
        "GITHUB_RUN_ATTEMPT": "1", "GITHUB_SHA": APPROVED, "IOS_RUNTIME_REVIEWED_BUILD_COMMIT": APPROVED,
    }
    return lock, lock_sha, review, env


def r1_metadata():
    lock = example()[0]
    lock["runtimeTag"] = "ios-runtime-arm64-r1"
    for k, (size, hash_value) in guard.R1.items():
        lock["artifacts"][k].update(bytes=size, sha256=hash_value)
    return lock


def make_output(directory, lock):
    directory.mkdir()
    manifest = {**deepcopy(lock), "delivery": "bundled"}
    (directory / "runtime-manifest.json").write_text(json.dumps(manifest))
    for key, filename in guard.PAYLOADS.items():
        (directory / filename).write_bytes(DATA[key])
    return manifest


class RuntimeValidationTest(unittest.TestCase):
    def test_official_current_lock_metadata_and_r1_build_blocked(self):
        script = Path(guard.__file__)
        for mode in ("validate", "preflight", "build"):
            with self.subTest(mode=mode):
                result = subprocess.run([sys.executable, "-B", str(script), mode],
                                        capture_output=True, text=True, timeout=10)
                lock, _ = guard.read_json(guard.LOCK)
                if lock["runtimeTag"] != "ios-runtime-arm64-r1":
                    self.skipTest("repository no longer has the historical r1 lock")
                self.assertEqual(result.returncode, {"validate": 0, "preflight": 1, "build": 1}[mode])
                self.assertIn("lock metadata only" if mode == "validate" else "Nothing published.",
                              result.stdout + result.stderr)

    def test_r1_mutation_and_r1_bytes_under_future_tag_are_rejected(self):
        old = r1_metadata()
        self.assertEqual(guard.validate_lock(old), 1)
        for field, value in (("runtimeTag", "ios-runtime-arm64-r2"), ("alpineVersion", "3.99.1")):
            changed = deepcopy(old)
            changed[field] = value
            if field == "alpineVersion":
                changed["artifacts"]["baseRootfs"]["sha256"] = "1" * 64
            with self.subTest(field=field), self.assertRaises(ValueError):
                guard.validate_lock(changed)
        lock, lock_sha, review, env = example()
        for key in guard.PAYLOADS:
            with self.subTest(key=key), self.assertRaises(ValueError):
                changed = deepcopy(lock)
                changed["artifacts"][key]["sha256"] = guard.R1[key][1]
                guard.allow_build(changed, lock_sha, review, env, APPROVED)

    def test_valid_future_only_in_reviewed_context(self):
        lock, lock_sha, review, env = example()
        guard.allow_build(lock, lock_sha, review, env, APPROVED)
        for key, replacement in {
            "GITHUB_REF": "refs/tags/ios-runtime-arm64-r2", "GITHUB_EVENT_NAME": "push",
            "GITHUB_REPOSITORY": "different/grassbag", "GITHUB_REPOSITORY_ID": "1469992216",
            "GITHUB_RUN_ATTEMPT": "2", "GITHUB_SHA": "2" * 40, "IOS_RUNTIME_REVIEWED_BUILD_COMMIT": "",
        }.items():
            with self.subTest(key=key), self.assertRaises(ValueError):
                guard.allow_build(lock, lock_sha, review, {**env, key: replacement}, APPROVED)

    def test_review_is_not_a_bare_enable_flag(self):
        lock, lock_sha, review, env = example()
        for candidate in ({}, {**review, "runtimeTag": "ios-runtime-arm64-r3"},
                          {**review, "lockSha256": "a" * 64}, {**review, "npmLockSha256": "build"},
                          {**review, "upload": True}):
            with self.subTest(recipe=candidate), self.assertRaises(ValueError):
                guard.allow_build(lock, lock_sha, candidate, env, APPROVED)

    def test_invalid_namespace_and_injection_like_input_rejected(self):
        for key, val in (("runtimeTag", "ios-runtime-arm64-r002"), ("runtimeTag", "r2"),
                         ("runtimeTag", "ios-runtime-arm64-r2\nuntrusted"),
                         ("nodeVersion", "24.24.0\nuntrusted"), ("dshVersion", "npm:other"),
                         ("dshSpec", "@deepseek-ai/dsh@latest")):
            lock = example()[0]
            with self.subTest(key=key, val=val), self.assertRaises(ValueError):
                guard.validate_lock({**lock, key: val})

    def test_duplicate_json_keys_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            p = Path(temp) / "metadata"
            p.write_text('{"digest":"one","digest":"two"}')
            with self.assertRaises(ValueError):
                guard.read_json(p)

    def test_tag_get_is_exact_anonymous_and_requires_two_404s(self):
        calls = []
        def missing(url):
            calls.append(url)
            raise HTTPError(url, 404, "", None, None)

        guard.require_unused_tag("ios-runtime-arm64-r2", missing)
        self.assertEqual(calls, [
            "https://api.github.com/repos/moduqishi/grassbag/git/ref/tags/ios-runtime-arm64-r2",
            "https://api.github.com/repos/moduqishi/grassbag/releases/tags/ios-runtime-arm64-r2",
        ])
        for code in (301, 403, 429, 503):
            with self.subTest(status=code), self.assertRaises(ValueError):
                guard.require_unused_tag("ios-runtime-arm64-r2",
                                         lambda url: missing_http(url, code))
        with self.assertRaises(ValueError):
            guard.require_unused_tag("ios-runtime-arm64-r2", lambda url: io.BytesIO(b"{}"))

    def test_alpine_download_pin_verified_before_builder_input(self):
        with tempfile.TemporaryDirectory() as temp:
            destination = Path(temp) / "minirootfs"
            calls = []
            def transport(url):
                calls.append(url)
                return io.BytesIO(b"synthetic Alpine fixture")

            guard.acquire_alpine("3.99.1", destination, digest(b"synthetic Alpine fixture"), transport)
            self.assertEqual(calls, ["https://dl-cdn.alpinelinux.org/alpine/v3.99/releases/aarch64/"
                                     "alpine-minirootfs-3.99.1-aarch64.tar.gz"])
            with self.assertRaises(ValueError):
                guard.acquire_alpine("3.99.1", destination.with_suffix(".other"), "2" * 64, transport)

    def test_runtime_output_exact_bytes_inventory_and_no_symlinks(self):
        lock = example()[0]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            out = root / "out"
            manifest = make_output(out, lock)
            guard.verified_output(out, lock)
            base = out / guard.PAYLOADS["baseRootfs"]
            base.write_bytes(b"x" * len(DATA["baseRootfs"]))
            with self.assertRaises(ValueError):
                guard.verified_output(out, lock)
            base.unlink()
            external = root / "external"
            external.write_bytes(DATA["baseRootfs"])
            base.symlink_to(external)
            with self.assertRaises(ValueError):
                guard.verified_output(out, lock)
            base.unlink()
            base.write_bytes(DATA["baseRootfs"])
            unrelated = out / "surprise.txt"
            unrelated.touch()
            with self.assertRaises(ValueError):
                guard.verified_output(out, lock)
            unrelated.unlink()
            manifest["runtimeTag"] = "ios-runtime-arm64-r1"
            (out / "runtime-manifest.json").write_text(json.dumps(manifest))
            with self.assertRaises(ValueError):
                guard.verified_output(out, lock)

    def test_builder_default_env_has_no_credentials_and_exports_nothing(self):
        lock, _, review, _ = example()
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            with patch("runtime_validation.Path", side_effect=lambda s: root / s), \
                 patch.object(guard, "require_unused_tag") as tag_check, \
                 patch.object(guard, "acquire_alpine") as fetch, \
                 patch.object(guard.subprocess, "run") as run:
                original_run = run
                def worker(args, **options):
                    env = options["env"]
                    self.assertNotIn("MY_FAKE_SECRET", env)
                    self.assertNotIn("GITHUB_TOKEN", env)
                    self.assertNotIn("NODE_AUTH_TOKEN", env)
                    self.assertEqual(env["NPM_CONFIG_USERCONFIG"], "/dev/null")
                    self.assertNotEqual(env["NPM_CONFIG_GLOBALCONFIG"], env["NPM_CONFIG_USERCONFIG"])
                    self.assertTrue(env["NPM_CONFIG_GLOBALCONFIG"].startswith(str(root)))
                    if args[0] == "node":
                        return subprocess.CompletedProcess(args, stdout="v24.24.0\n", returncode=0)
                    self.assertEqual(args[:6], ["bash", str(guard.BUILDER), "--full", "--payloads-only",
                                                 "--fetch", "--out"])
                    self.assertEqual(options["stdout"], subprocess.DEVNULL)
                    self.assertEqual(options["stderr"], subprocess.DEVNULL)
                    make_output(Path(args[-1]), lock)
                    return subprocess.CompletedProcess(args, returncode=0)

                substages = []
                original_run.side_effect = worker
                guard.build(lock, review, root, {"PATH": "/usr/bin", "NODE_AUTH_TOKEN": "synthetic",
                                                 "GITHUB_TOKEN": "synthetic", "MY_FAKE_SECRET": "synthetic"},
                            on_substage=substages.append)
                self.assertEqual(substages, [
                    "unused-tag", "staging-check", "acquire-alpine",
                    "node-version", "builder-script", "verify-output",
                ])
                self.assertEqual(run.call_count, 2)
                tag_check.assert_called_once_with("ios-runtime-arm64-r2")
                fetch.assert_called_once()
                self.assertFalse(any(root.glob("gb-runtime-ci-*")))

    def test_verified_output_reports_public_payload_diff_without_paths(self):
        lock = example()[0]
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "secret-dir" / "out"
            out.parent.mkdir()
            manifest = make_output(out, lock)
            changed = b"different engine bytes!"
            engine_path = out / guard.PAYLOADS["engineInit"]
            engine_path.write_bytes(changed)
            manifest["artifacts"]["engineInit"]["bytes"] = len(changed)
            manifest["artifacts"]["engineInit"]["sha256"] = digest(changed)
            (out / "runtime-manifest.json").write_text(json.dumps(manifest))

            with self.assertRaises(guard.ValidationError) as ctx:
                guard.verified_output(out, lock)
            self.assertEqual(ctx.exception.reason, "candidate payload mismatch")
            rendered = guard.format_failure("ephemeral build", "verify-output", ctx.exception)
            self.assertIn("substage=verify-output", rendered)
            self.assertIn("reason=candidate payload mismatch", rendered)
            self.assertIn(
                f"engineInit: actual_bytes={len(changed)} expected_bytes={len(DATA['engineInit'])} "
                f"actual_sha256={digest(changed)} expected_sha256={digest(DATA['engineInit'])}",
                rendered,
            )
            self.assertNotIn("baseRootfs:", rendered)
            self.assertNotIn("secret-dir", rendered)
            self.assertNotIn(str(temp), rendered)
            self.assertNotIn("ios-engine-init.gbag", rendered)

            # Manifest-only mismatch when actual file bytes still match lock.
            engine_path.write_bytes(DATA["engineInit"])
            with self.assertRaises(guard.ValidationError) as manifest_ctx:
                guard.verified_output(out, lock)
            self.assertEqual(manifest_ctx.exception.reason, "candidate manifest hash differs")

            # Non-dict manifest artifact entry is rejected cleanly.
            manifest["artifacts"]["engineInit"] = "not-an-object"
            (out / "runtime-manifest.json").write_text(json.dumps(manifest))
            with self.assertRaises(guard.ValidationError) as shape_ctx:
                guard.verified_output(out, lock)
            self.assertEqual(shape_ctx.exception.reason, "unexpected candidate manifest")

    def test_verified_output_summarizes_engine_archive_and_sanitizes_toolchain(self):
        lock = example()[0]
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "secret-dir" / "out"
            out.parent.mkdir()
            manifest = make_output(out, lock)
            engine_path = out / guard.PAYLOADS["engineInit"]
            with tarfile.open(engine_path, "w:gz") as tf:
                def add_bytes(name, payload):
                    info = tarfile.TarInfo(name=name)
                    info.size = len(payload)
                    tf.addfile(info, io.BytesIO(payload))

                add_bytes("dsh-gbridge/lib/secret-named-file.js", b"0123456789ab")
                add_bytes("./dsh-gbridge/package.json", b"abcdefgh")
                add_bytes("node_modules/pkg/index.js", b"x" * 20)
                add_bytes("package.json", b"y" * 15)
                add_bytes("stray-secret.txt", b"z" * 5)
                sym = tarfile.TarInfo(name="node_modules/.bin/cli")
                sym.type = tarfile.SYMTYPE
                sym.linkname = "../pkg/index.js"
                tf.addfile(sym)
                lnk = tarfile.TarInfo(name="node_modules/pkg/hardlink.js")
                lnk.type = tarfile.LNKTYPE
                lnk.linkname = "node_modules/pkg/index.js"
                tf.addfile(lnk)

            raw = engine_path.read_bytes()
            manifest["artifacts"]["engineInit"]["bytes"] = len(raw)
            manifest["artifacts"]["engineInit"]["sha256"] = digest(raw)
            (out / "runtime-manifest.json").write_text(json.dumps(manifest))

            def fake_run(args, **kwargs):
                if args == ["node", "--version"]:
                    return subprocess.CompletedProcess(args, 0, stdout="v24.24.0\n")
                if args == ["npm", "--version"]:
                    return subprocess.CompletedProcess(args, 0, stdout="11.21.3\n")
                if args == ["python3", "--version"]:
                    return subprocess.CompletedProcess(args, 0, stdout="Python 3.12.3\n")
                raise AssertionError(f"unexpected cmd: {args}")

            with patch.object(guard.subprocess, "run", side_effect=fake_run):
                with self.assertRaises(guard.ValidationError) as ctx:
                    guard.verified_output(out, lock, env={"PATH": "/usr/bin"})

            rendered = guard.format_failure("ephemeral build", "verify-output", ctx.exception)
            self.assertIn(
                "engineInit_summary: dsh_gbridge_files=2 dsh_gbridge_bytes=20 "
                "node_modules_files=1 node_modules_bytes=20 package_json_bytes=15 "
                "other_files=1 other_bytes=5 hardlinks=1 symlinks=1 total_members=7",
                rendered,
            )
            self.assertIn("engineInit_toolchain: node=v24.24.0 npm=11.21.3 python3=3.12.3", rendered)
            for forbidden in ("secret-named-file", "stray-secret", "secret-dir", "ios-engine-init.gbag", str(temp)):
                self.assertNotIn(forbidden, rendered)

            # Unsafe/leaky tool output must be redacted to 'unknown'.
            with patch.object(
                guard.subprocess,
                "run",
                return_value=subprocess.CompletedProcess(["node", "--version"], 0, stdout="/Users/secret/node v24\n"),
            ):
                self.assertEqual(guard._safe_tool_version(["node", "--version"]), "unknown")
            with patch.object(guard.subprocess, "run", side_effect=FileNotFoundError("no such file /secret")):
                self.assertEqual(guard._safe_tool_version(["missing", "--version"]), "unknown")

            # baseRootfs-only mismatch must not emit engineInit summary or invoke subprocesses.
            engine_path.write_bytes(DATA["engineInit"])
            manifest["artifacts"]["engineInit"]["bytes"] = len(DATA["engineInit"])
            manifest["artifacts"]["engineInit"]["sha256"] = digest(DATA["engineInit"])
            (out / "runtime-manifest.json").write_text(json.dumps(manifest))
            (out / guard.PAYLOADS["baseRootfs"]).write_bytes(b"b" * len(DATA["baseRootfs"]))
            with patch.object(guard.subprocess, "run") as run_mock:
                with self.assertRaises(guard.ValidationError) as base_ctx:
                    guard.verified_output(out, lock, env={"PATH": "/usr/bin"})
                run_mock.assert_not_called()
            base_rendered = guard.format_failure("ephemeral build", "verify-output", base_ctx.exception)
            self.assertNotIn("engineInit_summary:", base_rendered)
            self.assertNotIn("engineInit_toolchain:", base_rendered)

    def test_format_failure_redacts_commands_paths_env_and_external_bodies(self):
        secret = "TOP_SECRET_TOKEN_VALUE"
        secret_path = "/Users/private/secret/path"
        cpe = subprocess.CalledProcessError(
            returncode=42,
            cmd=["bash", secret_path, "--token", secret],
            output=f"stdout {secret}",
            stderr=f"stderr {secret_path}",
        )
        msg = guard.format_failure("ephemeral build", "builder-script", cpe)
        self.assertEqual(
            msg,
            "Runtime verification stopped at ephemeral build (substage=builder-script, exit=42). Nothing published.\n",
        )

        http_error = HTTPError(f"https://example.invalid/{secret}", 503, secret_path, None, None)
        try:
            for error, expected_token in (
                (subprocess.TimeoutExpired(cmd=[secret_path], timeout=10, output=secret), "error=timeout"),
                (ValueError(f"{secret_path}: {secret}"), "reason=invalid value"),
                (json.JSONDecodeError(secret, secret_path, 0), "reason=invalid metadata json"),
                (OSError(2, f"missing {secret}", secret_path), "error=os"),
                (KeyError(secret), "error=key"),
                (http_error, "error=http"),
            ):
                with self.subTest(error=type(error).__name__):
                    rendered = guard.format_failure("ephemeral build", "acquire-alpine", error)
                    self.assertIn(expected_token, rendered)
                    self.assertNotIn(secret, rendered)
                    self.assertNotIn(secret_path, rendered)
        finally:
            http_error.close()

    def test_build_records_failing_substage_for_main_exit_output(self):
        lock, lock_sha, review, env = example()
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            npm_lock = root / "runtime/pins" / f"dsh-{lock['dshVersion']}.package-lock.json"
            npm_lock.parent.mkdir(parents=True)
            npm_lock.write_bytes(b"synthetic npm lock")
            runner_temp = root / "tmp"
            runner_temp.mkdir()

            def fail_builder(args, **options):
                if args[0] == "node":
                    return subprocess.CompletedProcess(args, stdout="v24.24.0\n", returncode=0)
                raise subprocess.CalledProcessError(17, args, output="secret-out", stderr="secret-err")

            stderr = io.StringIO()
            with patch.object(sys, "argv", ["runtime_validation.py", "build"]), \
                 patch.object(guard, "read_json", side_effect=[(lock, lock_sha), (review, "r")]), \
                 patch.object(guard.subprocess, "check_output", return_value=APPROVED + "\n"), \
                 patch.dict(guard.os.environ, {**env, "PATH": "/usr/bin", "RUNNER_TEMP": str(runner_temp)}, clear=True), \
                 patch("runtime_validation.Path", side_effect=lambda s: root / s), \
                 patch.object(guard, "require_unused_tag"), \
                 patch.object(guard, "acquire_alpine"), \
                 patch.object(guard.subprocess, "run", side_effect=fail_builder), \
                 patch.object(sys, "stderr", stderr):
                with self.assertRaises(SystemExit) as exited:
                    guard.main()
            self.assertEqual(exited.exception.code, 1)
            output = stderr.getvalue()
            self.assertEqual(
                output,
                "Runtime verification stopped at ephemeral build (substage=builder-script, exit=17). Nothing published.\n",
            )
            self.assertNotIn("secret-out", output)
            self.assertNotIn("secret-err", output)

    def test_committed_r2_lock_and_reviewed_recipe_match_exact_hashes(self):
        lock, lock_sha = guard.read_json(guard.LOCK)
        if lock["runtimeTag"] == "ios-runtime-arm64-r1":
            self.skipTest("repository still holds historical r1 lock")
        self.assertGreater(guard.validate_lock(lock), 1)
        review, _ = guard.read_json(guard.REVIEW)
        env = {
            "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REF": "refs/heads/main",
            "GITHUB_REPOSITORY": guard.REPO,
            "GITHUB_REPOSITORY_ID": guard.REPO_ID,
            "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_SHA": APPROVED,
            "IOS_RUNTIME_REVIEWED_BUILD_COMMIT": APPROVED,
        }
        guard.allow_build(lock, lock_sha, review, env, APPROVED)
        npm_lock = Path("runtime/pins") / f"dsh-{lock['dshVersion']}.package-lock.json"
        guard.exact_file(npm_lock, 8 * 1024 * 1024, review["npmLockSha256"])


def missing_http(url, code):
    raise HTTPError(url, code, "", None, None)
