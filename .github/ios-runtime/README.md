# iOS runtime validation (not a release workflow)

The old iOS runtime publishing workflow is removed and is **not** replaced by
another publisher. Do not dispatch, rerun, rebuild or distribute the blocked
`ios-runtime-arm64-r1`. The committed r1 lock is readable as historical
metadata only. No r1 payload files are opened. The App release is separate
and unchanged.

Default manual run of **iOS Runtime (validate only by default)** on the
official `main`: validate the checkout's committed lock metadata and run the
synthetic Python tests. No package downloads, output artifacts, caches or tags.
Local equivalent, from repository root:

```sh
python3 -B .github/ios-runtime/runtime_validation.py validate
python3 -B -m unittest discover -s .github/ios-runtime -p 'test_*.py'
```

## Separately reviewed future candidate

The build lane ships without a recipe or an approved commit. For an independently
audited, immutable **r2 or later** candidate:

1. First audit the base and engine contents, certificate provenance, dependency
   pin, secrets, licenses/notices and corresponding source. Do not introduce
   private data or unsupported output into the public repository or its runners.
   Pin a new tag, the exact resulting sizes and digests, Alpine/node versions
   and an exact committed `runtime/pins/dsh-<version>.package-lock.json`.
2. A separately reviewed commit may add `.github/ios-runtime/reviewed-build.json`
   with exactly `runtimeTag`, `lockSha256`, `alpineArchiveSha256` (attested
   official Alpine aarch64 minirootfs, not a same-origin checksum fetched at
   build time) and `npmLockSha256` for that candidate. Digests are lowercase
   full SHA-256. The receipt binds the exact inputs but is not license clearance.
3. Only after that review, an authorized maintainer can set the non-secret
   repository variable `IOS_RUNTIME_REVIEWED_BUILD_COMMIT` to the exact reviewed
   40-character main SHA, then select **prepare_candidate** on the manual run.
   Changing a lock, recipe or any build input changes the approved commit.
   Clearing the variable prevents further builds; both approval and explicit
   opt-in are required. Validation on main stays available.

The build uses a new hosted checkout and scoped home, reads public dependency
sources anonymously, does not pass outbound credentials, refuses an already
visible runtime tag/release or ambiguous GitHub response, uses the existing
builder with the reviewed minirootfs and npm lock, and verifies both outputs
against the reviewed manifest and committed lock. A missing upstream read,
nondeterministic builder or byte mismatch fails closed. No package or debug-log
upload, cache, draft, tag or publishing step exists. Anonymous tag checks do
not identify private drafts or reserve a name. Use a separately approved
publish workflow with protected logical identity, verified exact asset hashes
and license/source admission if a future candidate is authorized to ship.

GitHub documents that manual events require the workflow file on the default
branch. The replacement has a different filename so the removed publisher
does not remain a default-branch dispatch entry point. This does not cancel
prior runs or replace separate operational checks of the old workflow ID.
