#!/usr/bin/env bash
# Build reproducible GrassBag iOS / iPadOS ARM64 Dual-Layer Container runtime assets.
#
# Modes:
#   --thin (default):
#     Packages ONLY the tiny ~220KB IPA-coupled overlays (`ios-shims.gbag`, `gbridge.gbag`)
#     and generates `runtime-manifest.json` referencing the immutable remote runtime release
#     pinned in `runtime/ios-runtime-lock.json` (`ios-alpine-arm64.gbag` + `ios-engine-init.gbag`).
#     Keeps iOS IPA lean with on-demand resumable download, mirror acceleration & SHA-256 verification.
#
#   --full | --bundle-all:
#     Builds full `ios-alpine-arm64.gbag` (iSH-ARM64 fakefs Alpine 3.21.3 aarch64) and
#     `ios-engine-init.gbag` (pure-JS/WASM @deepseek-ai/dsh + dsh-gbridge for NodeMobile 24)
#     alongside `ios-shims.gbag`, `gbridge.gbag`, and `runtime-manifest.json` (used for publishing
#     GitHub iOS Runtime Releases or offline-bundled self-signed IPAs).
#
# Options:
#   --fetch                  Download upstream Alpine minirootfs & npm install DSH if missing (--full)
#   --update-lock            Rewrite `runtime/ios-runtime-lock.json` with newly built hashes (--full)
#   --payloads-only          Build only the two heavy payloads without IPA-only overlays (--full)
#   --fresh-only             Initialize absent slots only; do not replace an existing DSH core (--full)
#   --runtime-tag <tag>      Override immutable release tag (default from ios-runtime-lock.json)
#   --github-repo <o/r>      Override GitHub repository slug (default from ios-runtime-lock.json)
#   --out <dir> | <dir>      Output directory (default: app/ios/LocalPackages/GrassBagIosContainer/Resources/runtime)
set -euo pipefail
umask 022
# Append fallback tool paths without shadowing caller/CI-pinned toolchains (e.g. actions/setup-node
# on GitHub Hosted ubuntu-24.04 where /usr/local/bin holds the pre-installed default Node/npm).
export PATH="${PATH:+$PATH:}/opt/homebrew/bin:/usr/local/bin"
export COPYFILE_DISABLE=1

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
LOCK_FILE="$ROOT_DIR/runtime/ios-runtime-lock.json"

MODE="thin"
FETCH_MISSING=0
UPDATE_LOCK=0
PAYLOADS_ONLY=0
FRESH_ONLY=0
OUT_DIR=""
RUNTIME_TAG_OVERRIDE=""
GITHUB_REPO_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --thin) MODE="thin"; shift ;;
    --full|--bundle-all) MODE="full"; shift ;;
    --fetch) FETCH_MISSING=1; shift ;;
    --update-lock) UPDATE_LOCK=1; shift ;;
    --payloads-only) PAYLOADS_ONLY=1; shift ;;
    --fresh-only) FRESH_ONLY=1; shift ;;
    --runtime-tag) RUNTIME_TAG_OVERRIDE="${2:-}"; shift 2 ;;
    --github-repo) GITHUB_REPO_OVERRIDE="${2:-}"; shift 2 ;;
    --out) OUT_DIR="${2:-}"; shift 2 ;;
    -h|--help)
      sed -n '2,24p' "$0"
      exit 0
      ;;
    *)
      if [[ -z "$OUT_DIR" ]]; then OUT_DIR="$1"; fi
      shift
      ;;
  esac
done

OUT_DIR="${OUT_DIR:-$ROOT_DIR/app/ios/LocalPackages/GrassBagIosContainer/Resources/runtime}"
STAGING_DIR="$ROOT_DIR/runtime/.staging"
ARCH="${ARCH:-arm64}"

read_lock_field() {
  node -e "
    const fs = require('node:fs');
    const p = process.argv[1];
    const path = process.argv[2].split('.');
    if (!fs.existsSync(p)) process.exit(0);
    let cur = JSON.parse(fs.readFileSync(p, 'utf8'));
    for (const k of path) cur = cur && cur[k];
    if (cur !== undefined && cur !== null) {
      process.stdout.write(typeof cur === 'string' ? cur : JSON.stringify(cur));
    }
  " "$LOCK_FILE" "$1"
}

RUNTIME_TAG="${RUNTIME_TAG_OVERRIDE:-${RUNTIME_TAG:-$(read_lock_field runtimeTag)}}"
RUNTIME_TAG="${RUNTIME_TAG:-ios-runtime-arm64-r1}"
GITHUB_REPO="${GITHUB_REPO_OVERRIDE:-${GITHUB_REPO:-$(read_lock_field githubRepo)}}"
GITHUB_REPO="${GITHUB_REPO:-moduqishi/grassbag}"
DSH_VERSION="${DSH_VERSION:-$(read_lock_field dshVersion)}"
DSH_VERSION="${DSH_VERSION:-0.3.0-rc.2}"
DSH_SPEC="${DSH_SPEC:-@deepseek-ai/dsh@${DSH_VERSION}}"
ALPINE_VERSION="${ALPINE_VERSION:-$(read_lock_field alpineVersion)}"
ALPINE_VERSION="${ALPINE_VERSION:-3.21.3}"
ALPINE_SERIES="${ALPINE_VERSION%.*}"
# Official Alpine Linux 3.21.3 aarch64 minirootfs SHA-256 (dl-cdn.alpinelinux.org)
ALPINE_PINNED_3_21_3_SHA256="ead8a4b37867bd19e7417dd078748e2312c0aea364403d96758d63ea8ff261ea"
LOCK_ALPINE_SHA256="$(read_lock_field alpineSha256)"
EXPECTED_ALPINE_SHA=""
if [[ -n "$LOCK_ALPINE_SHA256" ]]; then
  EXPECTED_ALPINE_SHA="$LOCK_ALPINE_SHA256"
elif [[ "$ALPINE_VERSION" == "3.21.3" ]]; then
  EXPECTED_ALPINE_SHA="$ALPINE_PINNED_3_21_3_SHA256"
elif [[ -n "${ALPINE_SHA256:-}" ]]; then
  EXPECTED_ALPINE_SHA="$ALPINE_SHA256"
fi
NODE_VERSION="${NODE_VERSION:-$(read_lock_field nodeVersion)}"
NODE_VERSION="${NODE_VERSION:-24.24.0}"
CONTAINER_VERSION="${CONTAINER_VERSION:-$(read_lock_field containerVersion)}"
CONTAINER_VERSION="${CONTAINER_VERSION:-Alpine ${ALPINE_VERSION} aarch64 (iSH) · NodeMobile ${NODE_VERSION}}"
ADDON_BUILTIN_VERSION="${ADDON_BUILTIN_VERSION:-0.1.10}"
ENGINE_INSTALL_POLICY=""

fail() { echo "ERROR: $*" >&2; exit 1; }

# A thin IPA must describe the exact bytes behind the committed immutable tag.
# Environment variables may configure full builds, never relabel remote payloads.
if [[ "$MODE" == "thin" ]]; then
  [[ -f "$LOCK_FILE" ]] || fail "Missing $LOCK_FILE for --thin"
  [[ "$FETCH_MISSING" == 0 && "$PAYLOADS_ONLY" == 0 && "$FRESH_ONLY" == 0 && "$UPDATE_LOCK" == 0 ]] ||
    fail "--fetch, --payloads-only, --fresh-only and --update-lock require --full"
  for field in arch runtimeTag githubRepo containerVersion alpineVersion nodeVersion dshVersion dshSpec; do
    case "$field" in
      arch) supplied="$ARCH" ;;
      runtimeTag) supplied="$RUNTIME_TAG" ;;
      githubRepo) supplied="$GITHUB_REPO" ;;
      containerVersion) supplied="$CONTAINER_VERSION" ;;
      alpineVersion) supplied="$ALPINE_VERSION" ;;
      nodeVersion) supplied="$NODE_VERSION" ;;
      dshVersion) supplied="$DSH_VERSION" ;;
      dshSpec) supplied="$DSH_SPEC" ;;
    esac
    [[ -n "$supplied" && "$supplied" == "$(read_lock_field "$field")" ]] ||
      fail "--thin cannot override $field from runtime/ios-runtime-lock.json"
  done
  for artifact in baseRootfs engineInit; do
    hash="$(read_lock_field "artifacts.$artifact.sha256")"
    bytes="$(read_lock_field "artifacts.$artifact.bytes")"
    [[ "$hash" =~ ^[0-9a-f]{64}$ && "$bytes" =~ ^[1-9][0-9]{0,8}$ && "$bytes" -le 536870912 ]] ||
      fail "Invalid pinned artifact size or SHA-256: $artifact"
  done
  ENGINE_INSTALL_POLICY="$(read_lock_field engineInstallPolicy)"
else
  ENGINE_INSTALL_POLICY="$(read_lock_field engineInstallPolicy)"
  if [[ "$FRESH_ONLY" == "1" ]]; then
    ENGINE_INSTALL_POLICY="fresh-only"
  fi
fi
[[ -z "$ENGINE_INSTALL_POLICY" || "$ENGINE_INSTALL_POLICY" == "fresh-only" ]] ||
  fail "Unknown DSH seed policy: $ENGINE_INSTALL_POLICY"
[[ "$ARCH" == arm64 && "$DSH_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?$ &&
   "$DSH_SPEC" == "@deepseek-ai/dsh@$DSH_VERSION" ]] || fail "An exact ARM64 DSH release is required"

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

file_bytes() {
  stat -f%z "$1" 2>/dev/null || stat -c%s "$1"
}

# Pure-Python stdlib deterministic .tar.gz builder (sorted POSIX paths, fixed mtime,
# numeric uid/gid=0, deterministic hardlink deduplication, gzip mtime=0) so heavy
# runtime payloads are 100% bit-for-bit reproducible across runs and CI runners.
create_reproducible_tar_gz() {
  local src_dir="$1"
  local out_file="$2"
  python3 -B - "$src_dir" "$out_file" <<'PY'
import gzip
import os
from pathlib import Path
import stat
import sys
import tarfile

FIXED_MTIME = 1735689600  # 2025-01-01T00:00:00Z
src_root = Path(sys.argv[1]).resolve()
out_path = Path(sys.argv[2])

entries: list[tuple[str, Path]] = []
for root, dirs, files in os.walk(src_root, followlinks=False):
    dirs.sort()
    files.sort()
    root_path = Path(root)
    for name in dirs:
        p = root_path / name
        entries.append((p.relative_to(src_root).as_posix(), p))
    for name in files:
        p = root_path / name
        entries.append((p.relative_to(src_root).as_posix(), p))
entries.sort(key=lambda item: item[0])

seen_inodes: dict[tuple[int, int], str] = {}
with out_path.open("wb") as raw_out:
    with gzip.GzipFile(filename="", mode="wb", fileobj=raw_out, compresslevel=6, mtime=0) as gz:
        with tarfile.open(fileobj=gz, mode="w", format=tarfile.PAX_FORMAT) as tf:
            for rel, path in entries:
                st = os.lstat(path)
                ti = tarfile.TarInfo(name=rel)
                ti.mtime = FIXED_MTIME
                ti.uid = 0
                ti.gid = 0
                ti.uname = ""
                ti.gname = ""
                if stat.S_ISLNK(st.st_mode):
                    ti.type = tarfile.SYMTYPE
                    ti.mode = 0o777
                    ti.size = 0
                    ti.linkname = os.readlink(path)
                    tf.addfile(ti)
                elif stat.S_ISDIR(st.st_mode):
                    ti.type = tarfile.DIRTYPE
                    ti.mode = 0o755
                    ti.size = 0
                    tf.addfile(ti)
                elif stat.S_ISREG(st.st_mode):
                    inode_key = (st.st_dev, st.st_ino)
                    if st.st_nlink > 1 and inode_key in seen_inodes:
                        ti.type = tarfile.LNKTYPE
                        ti.mode = 0o755 if (st.st_mode & 0o111) else 0o644
                        ti.size = 0
                        ti.linkname = seen_inodes[inode_key]
                        tf.addfile(ti)
                    else:
                        if st.st_nlink > 1:
                            seen_inodes[inode_key] = rel
                        ti.type = tarfile.REGTYPE
                        ti.mode = 0o755 if (st.st_mode & 0o111) else 0o644
                        ti.size = st.st_size
                        with path.open("rb") as fh:
                            tf.addfile(ti, fh)
PY
}

mkdir -p "$OUT_DIR" "$STAGING_DIR/dl"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gb-ios-rt.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

TAR_CREATE_FLAGS=()
if tar --help 2>&1 | grep -q -- '--no-mac-metadata'; then
  TAR_CREATE_FLAGS+=(--no-mac-metadata)
fi

SHIMS_SHA=""
SHIMS_BYTES="0"
GBRIDGE_SHA=""
GBRIDGE_BYTES="0"
BRIDGE_VERSION="$(node -e 'console.log(JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")).version)' "$ROOT_DIR/packages/dsh-gbridge/package.json")"

# 1. Build clean dsh-gbridge stage
BRIDGE_STAGE="$WORK_DIR/dsh-gbridge"
mkdir -p "$BRIDGE_STAGE"
cp "$ROOT_DIR/packages/dsh-gbridge/package.json" "$BRIDGE_STAGE/"
cp "$ROOT_DIR/packages/dsh-gbridge/README.md" "$BRIDGE_STAGE/" 2>/dev/null || true
cp -R "$ROOT_DIR/packages/dsh-gbridge/lib" "$BRIDGE_STAGE/lib"
for dir in presets skills locale client; do
  if [[ -d "$ROOT_DIR/packages/dsh-gbridge/$dir" ]]; then
    cp -R "$ROOT_DIR/packages/dsh-gbridge/$dir" "$BRIDGE_STAGE/$dir"
  fi
done
for file in icon.svg cordis.patch.yml; do
  if [[ -f "$ROOT_DIR/packages/dsh-gbridge/$file" ]]; then
    cp "$ROOT_DIR/packages/dsh-gbridge/$file" "$BRIDGE_STAGE/$file"
  fi
done
find "$BRIDGE_STAGE" \( -name '.DS_Store' -o -name '._*' \) -delete
[[ -d "$BRIDGE_STAGE/lib" && -f "$BRIDGE_STAGE/lib/index.js" ]] ||
  fail "bundled lib/index.js missing from iOS gbridge stage"
[[ -d "$BRIDGE_STAGE/presets" && -f "$BRIDGE_STAGE/presets/xiaomajiang/cordis.patch.yml" ]] ||
  fail "bundled preset presets/xiaomajiang/cordis.patch.yml missing from iOS gbridge stage"
[[ -d "$BRIDGE_STAGE/skills" && -f "$BRIDGE_STAGE/skills/grassbag-miniapp-builder/SKILL.md" ]] ||
  fail "bundled skill skills/grassbag-miniapp-builder/SKILL.md missing from iOS gbridge stage"
[[ -d "$BRIDGE_STAGE/locale" && -f "$BRIDGE_STAGE/locale/zh.json" && -f "$BRIDGE_STAGE/locale/en.json" ]] ||
  fail "bundled locale/*.json missing from iOS gbridge stage"
[[ -f "$BRIDGE_STAGE/icon.svg" && -f "$BRIDGE_STAGE/cordis.patch.yml" ]] ||
  fail "bundled icon.svg or cordis.patch.yml missing from iOS gbridge stage"

if [[ "$PAYLOADS_ONLY" == "0" ]]; then
  # Package ios-shims.gbag
  SHIMS_STAGE="$WORK_DIR/ios-shims"
  mkdir -p "$SHIMS_STAGE/ios-bin"
  for shim_file in "$ROOT_DIR"/runtime/shims/ios/*.mjs; do
    [[ -f "$shim_file" ]] || continue
    [[ "$(basename "$shim_file")" == *.test.mjs ]] && continue
    cp "$shim_file" "$SHIMS_STAGE/"
  done
  cp "$ROOT_DIR"/runtime/shims/ios/ios-bin/* "$SHIMS_STAGE/ios-bin/"
  chmod +x "$SHIMS_STAGE"/ios-bin/*
  if [[ -f "$ROOT_DIR/runtime/shims/ca-certificates.crt" ]]; then
    cp "$ROOT_DIR/runtime/shims/ca-certificates.crt" "$SHIMS_STAGE/ca-certificates.crt"
  fi
  if find "$SHIMS_STAGE" -name '*.test.mjs' | grep . >/dev/null; then
    fail "ios-shims stage must not contain *.test.mjs files"
  fi
  SHIMS_TAR="$OUT_DIR/ios-shims.gbag"
  tar ${TAR_CREATE_FLAGS[@]+"${TAR_CREATE_FLAGS[@]}"} --exclude='*.test.mjs' -C "$SHIMS_STAGE" -czf "$SHIMS_TAR" .
  if tar -tzf "$SHIMS_TAR" | grep -E '\.test\.mjs$' >/dev/null; then
    fail "ios-shims.gbag must not contain *.test.mjs files"
  fi
  SHIMS_SHA="$(sha256_file "$SHIMS_TAR")"
  SHIMS_BYTES="$(file_bytes "$SHIMS_TAR")"

  # Package gbridge.gbag
  GBRIDGE_TAR="$OUT_DIR/gbridge.gbag"
  tar ${TAR_CREATE_FLAGS[@]+"${TAR_CREATE_FLAGS[@]}"} -C "$BRIDGE_STAGE" -czf "$GBRIDGE_TAR" .
  GBRIDGE_SHA="$(sha256_file "$GBRIDGE_TAR")"
  GBRIDGE_BYTES="$(file_bytes "$GBRIDGE_TAR")"
fi

BASE_SHA=""
BASE_BYTES=""
ENGINE_SHA=""
ENGINE_BYTES=""

if [[ "$MODE" == "thin" ]]; then
  rm -f "$OUT_DIR/ios-alpine-arm64.gbag" "$OUT_DIR/ios-engine-init.gbag"
  [[ -f "$LOCK_FILE" ]] || fail "Missing $LOCK_FILE for --thin"
  BASE_SHA="$(read_lock_field artifacts.baseRootfs.sha256)"
  BASE_BYTES="$(read_lock_field artifacts.baseRootfs.bytes)"
  ENGINE_SHA="$(read_lock_field artifacts.engineInit.sha256)"
  ENGINE_BYTES="$(read_lock_field artifacts.engineInit.bytes)"
  [[ "$BASE_SHA" =~ ^[0-9a-f]{64}$ && "$ENGINE_SHA" =~ ^[0-9a-f]{64}$ ]] ||
    fail "Invalid artifact SHA-256 in $LOCK_FILE"
  [[ "$BASE_BYTES" =~ ^[1-9][0-9]{0,8}$ && "$BASE_BYTES" -le 536870912 &&
     "$ENGINE_BYTES" =~ ^[1-9][0-9]{0,8}$ && "$ENGINE_BYTES" -le 536870912 ]] ||
    fail "Invalid artifact byte size in $LOCK_FILE"
  DELIVERY_MODE="remote"
else
  DELIVERY_MODE="bundled"
  ALPINE_TAR="$STAGING_DIR/dl/alpine-minirootfs-${ALPINE_VERSION}-aarch64.tar.gz"
  DSH_STAGE_CACHE="$STAGING_DIR/dsh-ios-js-${DSH_VERSION}"
  DSH_PIN="$ROOT_DIR/runtime/pins/dsh-${DSH_VERSION}.package-lock.json"

  if [[ "$FETCH_MISSING" == "1" ]]; then
    if [[ ! -f "$ALPINE_TAR" ]]; then
      [[ "$EXPECTED_ALPINE_SHA" =~ ^[0-9a-f]{64}$ ]] ||
        fail "Missing pinned SHA-256 for Alpine ${ALPINE_VERSION} (set alpineSha256 in $LOCK_FILE or ALPINE_SHA256; refusing to trust same-origin .sha256)"
      ALPINE_URL="https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_SERIES}/releases/aarch64/alpine-minirootfs-${ALPINE_VERSION}-aarch64.tar.gz"
      echo "[GrassBag iOS Runtime] Downloading Alpine ${ALPINE_VERSION} aarch64 minirootfs..."
      curl -fsSL --retry 3 --retry-delay 2 "$ALPINE_URL" -o "${ALPINE_TAR}.part"
      GOT_ALPINE_SHA="$(sha256_file "${ALPINE_TAR}.part")"
      [[ "$GOT_ALPINE_SHA" == "$EXPECTED_ALPINE_SHA" ]] || {
        rm -f "${ALPINE_TAR}.part"
        fail "Alpine minirootfs SHA-256 mismatch ($GOT_ALPINE_SHA != $EXPECTED_ALPINE_SHA)"
      }
      mv "${ALPINE_TAR}.part" "$ALPINE_TAR"
    fi

    if [[ ! -d "$DSH_STAGE_CACHE/node_modules/@deepseek-ai/dsh" ]]; then
      echo "[GrassBag iOS Runtime] Installing ${DSH_SPEC} from reviewed pin..."
      rm -rf "$DSH_STAGE_CACHE"
      mkdir -p "$DSH_STAGE_CACHE"
      cat > "$DSH_STAGE_CACHE/package.json" <<EOF
{
  "name": "dsh-linux-arm64",
  "version": "1.0.0",
  "private": true,
  "type": "commonjs",
  "dependencies": {
    "@deepseek-ai/dsh": "${DSH_VERSION}"
  },
  "optionalDependencies": {
    "node-addon-require-builtin-linux-arm64-gnu": "${ADDON_BUILTIN_VERSION}"
  }
}
EOF
      (
        cd "$DSH_STAGE_CACHE"
        args=(--os=linux --cpu=arm64 --libc=glibc --omit=dev --ignore-scripts --no-audit --no-fund --strict-ssl --registry=https://registry.npmjs.org/)
        if [[ -f "$DSH_PIN" ]]; then
          cp "$DSH_PIN" package-lock.json
          node "$ROOT_DIR/runtime/scripts/verify-engine-lock.mjs" package-lock.json "$DSH_VERSION" "$ADDON_BUILTIN_VERSION"
          npm ci "${args[@]}"
        else
          npm install "${args[@]}"
        fi
      )
    fi
  fi

  [[ -f "$ALPINE_TAR" ]] || fail "Missing $ALPINE_TAR (pass --fetch)"
  if [[ -n "$EXPECTED_ALPINE_SHA" ]]; then
    [[ "$EXPECTED_ALPINE_SHA" =~ ^[0-9a-f]{64}$ ]] ||
      fail "Invalid pinned Alpine SHA-256: $EXPECTED_ALPINE_SHA"
    GOT_ALPINE_SHA="$(sha256_file "$ALPINE_TAR")"
    [[ "$GOT_ALPINE_SHA" == "$EXPECTED_ALPINE_SHA" ]] ||
      fail "Cached Alpine minirootfs SHA-256 mismatch ($GOT_ALPINE_SHA != $EXPECTED_ALPINE_SHA)"
  fi
  [[ -d "$DSH_STAGE_CACHE/node_modules/@deepseek-ai/dsh" ]] || fail "Missing $DSH_STAGE_CACHE (pass --fetch)"

  # 2. Build ios-alpine-arm64.gbag (iSH-ARM64 fakefs format: data/ + meta.db + .arch)
  OVERLAY_DIR="$WORK_DIR/alpine-overlay"
  mkdir -p "$OVERLAY_DIR/etc/profile.d" \
           "$OVERLAY_DIR/etc/ssl/certs" \
           "$OVERLAY_DIR/usr/local/bin" \
           "$OVERLAY_DIR/root/workspace" \
           "$OVERLAY_DIR/var/grassbag/documents" \
           "$OVERLAY_DIR/tmp/grassbag-shared"

  cat > "$OVERLAY_DIR/etc/resolv.conf" <<'EOF'
nameserver 223.5.5.5
nameserver 8.8.8.8
nameserver 1.1.1.1
EOF
  cat > "$OVERLAY_DIR/etc/hosts" <<'EOF'
127.0.0.1 localhost
::1 localhost
EOF
  cat > "$OVERLAY_DIR/etc/motd" <<'EOF'
GrassBag iOS Alpine Linux Container (aarch64 · iSH-ARM64 + NodeMobile 24)
Workspace: /root/workspace (shared live with local DSH engine)
Use `apk add git python3 curl jq ripgrep bash` to install Alpine packages.
EOF
  cat > "$OVERLAY_DIR/etc/profile.d/grassbag.sh" <<'EOF'
export HOME="/root"
export DSH_HOME="/root/.dsh"
export TERM="${TERM:-xterm-256color}"
export LANG="C.UTF-8"
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin"
if [ -f /etc/grassbag-rpc.env ]; then
  . /etc/grassbag-rpc.env
fi
export PS1='grassbag:\w\# '
EOF
  if [[ -f "$ROOT_DIR/runtime/shims/ca-certificates.crt" ]]; then
    cp "$ROOT_DIR/runtime/shims/ca-certificates.crt" "$OVERLAY_DIR/etc/ssl/certs/ca-certificates.crt"
  fi
  for f in "$ROOT_DIR"/runtime/shims/ios/ios-bin/*; do
    base="$(basename "$f")"
    if [[ "$base" == "bash-fallback" ]]; then
      mkdir -p "$OVERLAY_DIR/bin"
      cp "$f" "$OVERLAY_DIR/bin/bash"
      chmod 0755 "$OVERLAY_DIR/bin/bash"
    else
      cp "$f" "$OVERLAY_DIR/usr/local/bin/$base"
      chmod 0755 "$OVERLAY_DIR/usr/local/bin/$base"
    fi
  done

  # Normalize all overlay directory and file modes regardless of host/git checkout umask
  # (e.g. GitHub Hosted ubuntu-24.04 non-root runner umask 0002 vs root umask 0022) so
  # fakefsify.py records identical POSIX modes into meta.db across every build environment.
  find "$OVERLAY_DIR" -type d -exec chmod 0755 {} +
  find "$OVERLAY_DIR" -type f ! -perm -0100 -exec chmod 0644 {} +
  find "$OVERLAY_DIR" -type f -perm -0100 -exec chmod 0755 {} +

  FAKEFS_STAGE="$WORK_DIR/alpine-fakefs"
  echo "[GrassBag iOS Runtime] Building iSH-ARM64 fakefs from Alpine ${ALPINE_VERSION} aarch64..."
  python3 -B "$ROOT_DIR/runtime/scripts/fakefsify.py" "$ALPINE_TAR" "$FAKEFS_STAGE" --overlay "$OVERLAY_DIR"

  BASE_TAR="$OUT_DIR/ios-alpine-arm64.gbag"
  create_reproducible_tar_gz "$FAKEFS_STAGE" "$BASE_TAR"
  BASE_SHA="$(sha256_file "$BASE_TAR")"
  BASE_BYTES="$(file_bytes "$BASE_TAR")"
  echo "[GrassBag iOS Runtime] ios-alpine-arm64.gbag: $((BASE_BYTES / 1024)) KiB ($BASE_BYTES bytes)"

  # 3. Build ios-engine-init.gbag (pure-JS @deepseek-ai/dsh + dsh-gbridge for NodeMobile 24)
  ENGINE_STAGE="$WORK_DIR/ios-engine-init"
  mkdir -p "$ENGINE_STAGE"
  cp "$DSH_STAGE_CACHE/package.json" "$ENGINE_STAGE/"
  cp -R "$DSH_STAGE_CACHE/node_modules" "$ENGINE_STAGE/node_modules"

  # Remove npm hidden install state and native/desktop/WASM optional packages unused on iOS NodeMobile
  # (handled by ios-shim.mjs & ImageIO/iSH) so output bytes are identical across host arch & npm versions.
  rm -rf \
    "$ENGINE_STAGE/node_modules/.package-lock.json" \
    "$ENGINE_STAGE/node_modules/@deepseek-ai/libreoffice-kit-"* \
    "$ENGINE_STAGE/node_modules/@deepseek-ai/dsh-experimental-cua-macos" \
    "$ENGINE_STAGE/node_modules/@deepseek-ai/dsh-cua-macos" \
    "$ENGINE_STAGE/node_modules/@deepseek-ai/dsh-cua-windows" \
    "$ENGINE_STAGE/node_modules/@deepseek-ai/node-addon-system-"* \
    "$ENGINE_STAGE/node_modules/@img" \
    "$ENGINE_STAGE/node_modules/@emnapi" \
    "$ENGINE_STAGE/node_modules/@koromix" \
    "$ENGINE_STAGE/node_modules/@vscode/ripgrep/bin" \
    "$ENGINE_STAGE/node_modules/@vscode/ripgrep-"* \
    "$ENGINE_STAGE/node_modules/sherpa-onnx-"* \
    "$ENGINE_STAGE/node_modules/node-pty" \
    "$ENGINE_STAGE/node_modules/node-addon-require-builtin-"* \
    "$ENGINE_STAGE/node_modules/@deepseek-ai/libreoffice-kit/frame-forwarding/prebuilds"

  find "$ENGINE_STAGE/node_modules" \( -name "*.node" -o -name "*.so" -o -name "*.dylib" -o -name "*.dll" -o -name "*.exe" -o -name "*.map" -o -name "*.d.ts" -o -name "*.d.mts" -o -name "*.d.cts" \) -delete
  find "$ENGINE_STAGE/node_modules/@deepseek-ai" -maxdepth 2 -type d \( -name "src" -o -name "docs" \) -exec rm -rf {} +

  # Deduplicate nested identical `zod` copies
  if [[ -f "$ENGINE_STAGE/node_modules/zod/package.json" ]]; then
    node -e '
      const fs = require("node:fs");
      const path = require("node:path");
      const rootDir = path.join(process.argv[1], "node_modules");
      const rootZod = JSON.parse(fs.readFileSync(path.join(rootDir, "zod", "package.json"), "utf8"));
      const rootExports = JSON.stringify(rootZod.exports || {});
      let removed = 0;
      const scopeDir = path.join(rootDir, "@deepseek-ai");
      if (fs.existsSync(scopeDir)) {
        for (const name of fs.readdirSync(scopeDir)) {
          const nestedZodDir = path.join(scopeDir, name, "node_modules", "zod");
          const pkgPath = path.join(nestedZodDir, "package.json");
          if (!fs.existsSync(pkgPath)) continue;
          try {
            const nested = JSON.parse(fs.readFileSync(pkgPath, "utf8"));
            if (nested.version === rootZod.version && JSON.stringify(nested.exports || {}) === rootExports) {
              fs.rmSync(nestedZodDir, { recursive: true, force: true });
              removed += 1;
            }
          } catch {}
        }
      }
      const rootZodSrc = path.join(rootDir, "zod", "src");
      if (fs.existsSync(rootZodSrc)) fs.rmSync(rootZodSrc, { recursive: true, force: true });
      console.log(`[GrassBag iOS Runtime] Deduplicated ${removed} nested zod copy(ies)`);
    ' "$ENGINE_STAGE"
  fi

  cp -R "$BRIDGE_STAGE" "$ENGINE_STAGE/dsh-gbridge"

  ENGINE_TAR="$OUT_DIR/ios-engine-init.gbag"
  echo "[GrassBag iOS Runtime] Compressing ios-engine-init.gbag..."
  create_reproducible_tar_gz "$ENGINE_STAGE" "$ENGINE_TAR"
  ENGINE_SHA="$(sha256_file "$ENGINE_TAR")"
  ENGINE_BYTES="$(file_bytes "$ENGINE_TAR")"
  echo "[GrassBag iOS Runtime] ios-engine-init.gbag: $((ENGINE_BYTES / 1024 / 1024)) MiB ($ENGINE_BYTES bytes)"

  if [[ "$UPDATE_LOCK" == "1" ]]; then
    node -e "
      const fs = require('node:fs');
      const lock = {
        schemaVersion: 4,
        platform: 'ios',
        arch: process.argv[2],
        runtimeTag: process.argv[3],
        githubRepo: process.argv[4],
        containerVersion: process.argv[5],
        alpineVersion: process.argv[6],
        nodeVersion: process.argv[7],
        dshVersion: process.argv[8],
        dshSpec: process.argv[9],
        ...(process.argv[14] ? { engineInstallPolicy: process.argv[14] } : {}),
        mirrorPrefixes: ['https://gh-proxy.com/', 'https://gh-proxy.org/'],
        artifacts: {
          baseRootfs: {
            filename: 'ios-alpine-arm64.gbag',
            sha256: process.argv[10],
            bytes: Number(process.argv[11]),
          },
          engineInit: {
            filename: 'ios-engine-init.gbag',
            sha256: process.argv[12],
            bytes: Number(process.argv[13]),
          },
        },
      };
      fs.writeFileSync(process.argv[1], JSON.stringify(lock, null, 2) + '\n', 'utf8');
    " "$LOCK_FILE" "$ARCH" "$RUNTIME_TAG" "$GITHUB_REPO" "$CONTAINER_VERSION" \
      "$ALPINE_VERSION" "$NODE_VERSION" "$DSH_VERSION" "$DSH_SPEC" \
      "$BASE_SHA" "$BASE_BYTES" "$ENGINE_SHA" "$ENGINE_BYTES" "$ENGINE_INSTALL_POLICY"
    echo "[GrassBag iOS Runtime] Updated $LOCK_FILE"
  fi
fi

# 4. Emit schemaVersion 4 runtime-manifest.json consumed by Swift IosRuntimeController
node -e "
  const fs = require('node:fs');
  const [
    manifestOut, lockFile, arch, runtimeTag, githubRepo, containerVersion,
    nodeVersion, dshVersion, dshSpec, bridgeVersion, delivery,
    shimsSha, shimsBytes, gbridgeSha, gbridgeBytes,
    baseSha, baseBytes, engineSha, engineBytes, engineInstallPolicy, payloadsOnly,
  ] = process.argv.slice(1);

  const DEFAULT_MIRROR_PREFIXES = ['https://gh-proxy.com/', 'https://gh-proxy.org/'];
  const RETIRED_MIRROR_HOSTS = new Set(['ghfast.top']);
  const isHealthyMirrorPrefix = (raw) => {
    if (typeof raw !== 'string') return false;
    const trimmed = raw.trim();
    if (!trimmed.startsWith('https://')) return false;
    try {
      const host = new URL(trimmed).hostname.toLowerCase();
      return host.length > 0 && !RETIRED_MIRROR_HOSTS.has(host);
    } catch {
      return false;
    }
  };

  let mirrorPrefixes = [];
  if (fs.existsSync(lockFile)) {
    try {
      const lock = JSON.parse(fs.readFileSync(lockFile, 'utf8'));
      if (Array.isArray(lock.mirrorPrefixes)) {
        mirrorPrefixes = lock.mirrorPrefixes.filter(isHealthyMirrorPrefix);
      }
    } catch {}
  }
  for (const fallback of DEFAULT_MIRROR_PREFIXES) {
    const cleanFallback = fallback.replace(/\/+$/, '');
    if (!mirrorPrefixes.some((p) => p.replace(/\/+$/, '') === cleanFallback)) {
      mirrorPrefixes.push(fallback);
    }
  }

  const directBase = 'https://github.com/' + githubRepo + '/releases/download/' + runtimeTag;
  const buildUrls = (filename) => [
    ...mirrorPrefixes.map((p) => p.replace(/\/+$/, '') + '/' + directBase + '/' + filename),
    directBase + '/' + filename,
  ];
  console.log('[GrassBag iOS Runtime] Resolved mirrors: ' + mirrorPrefixes.join(', ') + ' (+ direct github.com)');

  const manifest = {
    schemaVersion: 4,
    platform: 'ios',
    arch,
    runtimeTag,
    githubRepo,
    delivery,
    containerVersion,
    nodeVersion,
    dshVersion,
    dshSpec,
    ...(engineInstallPolicy ? { engineInstallPolicy } : {}),
    bridgeVersion,
    mirrorPrefixes,
    artifacts: {
      ...(payloadsOnly === '1' ? {} : {
        shims: {
          asset: 'runtime/ios-shims.gbag',
          filename: 'ios-shims.gbag',
          delivery: 'bundled',
          sha256: shimsSha,
          bytes: Number(shimsBytes),
        },
        gbridge: {
          asset: 'runtime/gbridge.gbag',
          filename: 'gbridge.gbag',
          delivery: 'bundled',
          sha256: gbridgeSha,
          bytes: Number(gbridgeBytes),
        },
      }),
      baseRootfs: {
        asset: 'runtime/ios-alpine-arm64.gbag',
        filename: 'ios-alpine-arm64.gbag',
        delivery,
        sha256: baseSha,
        bytes: Number(baseBytes),
        urls: buildUrls('ios-alpine-arm64.gbag'),
      },
      engineInit: {
        asset: 'runtime/ios-engine-init.gbag',
        filename: 'ios-engine-init.gbag',
        delivery,
        sha256: engineSha,
        bytes: Number(engineBytes),
        urls: buildUrls('ios-engine-init.gbag'),
      },
    },
  };

  fs.writeFileSync(manifestOut, JSON.stringify(manifest, null, 2) + '\n', 'utf8');
" "$OUT_DIR/runtime-manifest.json" "$LOCK_FILE" "$ARCH" "$RUNTIME_TAG" "$GITHUB_REPO" \
  "$CONTAINER_VERSION" "$NODE_VERSION" "$DSH_VERSION" "$DSH_SPEC" "$BRIDGE_VERSION" \
  "$DELIVERY_MODE" "$SHIMS_SHA" "$SHIMS_BYTES" "$GBRIDGE_SHA" "$GBRIDGE_BYTES" \
  "$BASE_SHA" "$BASE_BYTES" "$ENGINE_SHA" "$ENGINE_BYTES" "$ENGINE_INSTALL_POLICY" "$PAYLOADS_ONLY"

echo "[GrassBag iOS Runtime] Manifest written to $OUT_DIR/runtime-manifest.json"
ls -lh "$OUT_DIR"
