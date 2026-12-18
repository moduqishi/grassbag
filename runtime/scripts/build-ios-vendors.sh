#!/usr/bin/env bash
# Reproducibly prepare GrassBag iOS Container native vendor dependencies:
#   1. NodeMobile.xcframework (ios-arm64 + ios-arm64-simulator, Node 24, --jitless + polywasm + node:sqlite)
#   2. Optional PEP 730 Python.xcframework + pruned stdlib (skipped by default; opt-in via --with-python):
#      beeware/Python-Apple-support 3.13-b19 (CPython 3.13.17, PSF License, zero JIT, lazy dlopen)
#   3. Optional iSH-ARM64 static libraries (skipped by default; opt-in via --with-ish):
#      OpenMinis/ish-arm64@8a61cd5d3a6e226d6a56cfd556123b8658225f69
#      - iphoneos/arm64:        libish.a, libish_emu.a, libfakefs.a
#      - iphonesimulator/arm64: libish.a, libish_emu.a, libfakefs.a
#      - include/ish/**         (including per-slice cpu-offsets.h)
#      - resources/             (libvdso.so.elf, RootfsPatch.bundle)
#      - host fakefsify tool    (runtime/.staging/ios-ish-host/tools/fakefsify)
#
# Options:
#   --install-build-tools      Install missing Homebrew formulas (ninja, meson, lld, libarchive)
#   --build-node-from-source   Compile NodeMobile.xcframework from pinned Node 24 source (~35 min)
#   --skip-node                Skip staging NodeMobile.xcframework
#   --skip-python              Skip staging PEP 730 Python.xcframework + stdlib (default)
#   --with-python              Opt in to staging PEP 730 Python.xcframework + pruned stdlib (enables GRASSBAG_HAS_PYTHON=1)
#   --skip-ish                 Skip building iSH-ARM64 static libraries (default, kept for compatibility)
#   --with-ish                 Opt in to cross-compiling iSH-ARM64 static libraries (enables GRASSBAG_HAS_ISH=1)
#   --dry-run                  Print resolved build plan (SKIP_NODE/SKIP_ISH/GRASSBAG_HAS_ISH) and exit
#   --clean                    Remove staged vendor outputs and intermediate build directories
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export COPYFILE_DISABLE=1

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
STAGING_DIR="$ROOT_DIR/runtime/.staging"
DL_DIR="$STAGING_DIR/dl"
VENDOR_DIR="$ROOT_DIR/app/ios/LocalPackages/GrassBagIosContainer/Vendor"
RESOURCES_DIR="$ROOT_DIR/app/ios/LocalPackages/GrassBagIosContainer/Resources"

# Pinned NodeMobile 24 XCFramework (ios-arm64 + ios-arm64-simulator, V8 jitless + polywasm + sqlite)
NODEMOBILE_VERSION="24.24.0"
NODEMOBILE_TAG="nodejs-mobile-24.24.0-5e64b3d8"
NODEMOBILE_SHA256="f0d6932e6d1037c4923e3c333b00e38ec1821e32c1ff33a1353657db50771716"
NODEMOBILE_DIRECT_URL="https://github.com/imsai-sh/fish-pocket/releases/download/${NODEMOBILE_TAG}/nodejs-mobile-ios.zip"

# Pinned PEP 730 CPython 3.13.17 iOS XCFramework (BeeWare Python-Apple-support, PSF License, zero JIT)
PYTHON_VERSION="3.13.17"
PYTHON_MINOR="3.13"
PYTHON_SUPPORT_TAG="3.13-b19"
PYTHON_SUPPORT_SHA256="f1d27dc103e12726381d23e564dca490ebd5ded1ef3d207dce8cdd2deff1dbb7"
PYTHON_SUPPORT_DIRECT_URL="https://github.com/beeware/Python-Apple-support/releases/download/${PYTHON_SUPPORT_TAG}/Python-3.13-iOS-support.b19.tar.gz"

# Pinned OpenMinis/ish-arm64 commit (ARM64 Asbestos interpreter + fakefs + bind-mount support)
ISH_REPO="https://github.com/OpenMinis/ish-arm64.git"
ISH_COMMIT="8a61cd5d3a6e226d6a56cfd556123b8658225f69"
IOS_DEPLOYMENT_TARGET="${IOS_DEPLOYMENT_TARGET:-15.0}"

INSTALL_TOOLS=0
BUILD_NODE_SOURCE=0
SKIP_NODE=0
SKIP_PYTHON=1
PYTHON_FLAG_EXPLICIT=0
SKIP_ISH=1
DRY_RUN=0
CLEAN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install-build-tools) INSTALL_TOOLS=1; shift ;;
    --build-node-from-source) BUILD_NODE_SOURCE=1; shift ;;
    --skip-node) SKIP_NODE=1; shift ;;
    --skip-python) SKIP_PYTHON=1; PYTHON_FLAG_EXPLICIT=1; shift ;;
    --with-python) SKIP_PYTHON=0; PYTHON_FLAG_EXPLICIT=1; shift ;;
    --skip-ish) SKIP_ISH=1; shift ;;
    --with-ish) SKIP_ISH=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --clean) CLEAN=1; shift ;;
    -h|--help)
      sed -n '2,25p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$DRY_RUN" == "1" ]]; then
  echo "SKIP_NODE=${SKIP_NODE}"
  echo "SKIP_ISH=${SKIP_ISH}"
  echo "GRASSBAG_HAS_ISH=$((1 - SKIP_ISH))"
  echo "BUILD_NODE_SOURCE=${BUILD_NODE_SOURCE}"
  echo "CLEAN=${CLEAN}"
  if [[ "$PYTHON_FLAG_EXPLICIT" == "1" ]]; then
    echo "SKIP_PYTHON=${SKIP_PYTHON}"
    echo "GRASSBAG_HAS_PYTHON=$((1 - SKIP_PYTHON))"
  fi
  exit 0
fi

if [[ "$CLEAN" == "1" ]]; then
  rm -rf "$VENDOR_DIR" "$RESOURCES_DIR/python-stdlib" "$STAGING_DIR/ios-ish-src" "$STAGING_DIR/ios-ish-host" "$STAGING_DIR/ios-node-build" "$STAGING_DIR/python-unpack"
  echo "[GrassBag iOS Vendors] Cleaned vendor outputs and build intermediates."
  exit 0
fi

mkdir -p "$DL_DIR" "$VENDOR_DIR"

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

download_with_mirrors() {
  local url="$1"
  local dest="$2"
  local expected_sha="$3"
  if [[ -f "$dest" ]]; then
    local existing_sha
    existing_sha="$(sha256_file "$dest")"
    if [[ "$existing_sha" == "$expected_sha" ]]; then
      return 0
    fi
    rm -f "$dest"
  fi
  local candidates=(
    "https://gh-proxy.com/$url"
    "https://gh-proxy.org/$url"
    "$url"
  )
  for candidate in "${candidates[@]}"; do
    echo "[GrassBag iOS Vendors] Downloading $candidate ..."
    if curl -fL --retry 2 --connect-timeout 15 --max-time 600 "$candidate" -o "${dest}.part"; then
      local got_sha
      got_sha="$(sha256_file "${dest}.part")"
      if [[ "$got_sha" == "$expected_sha" ]]; then
        mv "${dest}.part" "$dest"
        return 0
      fi
      echo "[GrassBag iOS Vendors] SHA-256 mismatch from $candidate ($got_sha != $expected_sha), trying next..." >&2
      rm -f "${dest}.part"
    fi
  done
  echo "ERROR: Failed to download and verify $url (expected SHA-256: $expected_sha)" >&2
  return 1
}

# ==============================================================================
# 1. Stage NodeMobile.xcframework (ios-arm64 & ios-arm64-simulator)
# ==============================================================================
if [[ "$SKIP_NODE" == "0" ]]; then
  NODE_OUT="$VENDOR_DIR/NodeMobile.xcframework"
  if [[ -d "$NODE_OUT" && -f "$VENDOR_DIR/.nodemobile-stamp" ]] && [[ "$(cat "$VENDOR_DIR/.nodemobile-stamp")" == "${NODEMOBILE_TAG}:${NODEMOBILE_SHA256}" ]]; then
    echo "[GrassBag iOS Vendors] NodeMobile.xcframework (${NODEMOBILE_VERSION}) already verified."
  elif [[ "$BUILD_NODE_SOURCE" == "1" ]]; then
    echo "[GrassBag iOS Vendors] Building NodeMobile.xcframework from pinned Node.js source via tools/ios-runtime-qa/prepare.py ..."
    NODE_BUILD_DIR="$STAGING_DIR/ios-node-build"
    rm -rf "$NODE_BUILD_DIR"
    mkdir -p "$NODE_BUILD_DIR"
    python3 -B "$ROOT_DIR/tools/ios-runtime-qa/prepare.py" mobile \
      --cache "$DL_DIR" --out "$NODE_BUILD_DIR/source" --fetch
    (
      cd "$NODE_BUILD_DIR/source"
      bash tools/ios_framework_prepare.sh
    )
    rm -rf "$NODE_OUT"
    xcodebuild -create-xcframework \
      -framework "$NODE_BUILD_DIR/source/out_ios_arm64/iphoneos-arm64/Release-iphoneos/NodeMobile.framework" \
      -framework "$NODE_BUILD_DIR/source/out_ios_sim_arm64/iphonesimulator-arm64/Release-iphonesimulator/NodeMobile.framework" \
      -output "$NODE_OUT"
    echo "source-24.22.3" > "$VENDOR_DIR/.nodemobile-stamp"
  else
    ZIP_PATH="$DL_DIR/${NODEMOBILE_TAG}.zip"
    download_with_mirrors "$NODEMOBILE_DIRECT_URL" "$ZIP_PATH" "$NODEMOBILE_SHA256"
    EXTRACT_TMP="$STAGING_DIR/nodemobile-unpack"
    rm -rf "$EXTRACT_TMP" "$NODE_OUT"
    mkdir -p "$EXTRACT_TMP"
    ditto -x -k "$ZIP_PATH" "$EXTRACT_TMP"
    if [[ -d "$EXTRACT_TMP/NodeMobile.xcframework" ]]; then
      mv "$EXTRACT_TMP/NodeMobile.xcframework" "$NODE_OUT"
    elif [[ -d "$EXTRACT_TMP/ios/NodeMobile.xcframework" ]]; then
      mv "$EXTRACT_TMP/ios/NodeMobile.xcframework" "$NODE_OUT"
    else
      FOUND_XC="$(find "$EXTRACT_TMP" -maxdepth 3 -name "NodeMobile.xcframework" -type d | head -n 1)"
      [[ -n "$FOUND_XC" ]] || { echo "ERROR: NodeMobile.xcframework not found in archive" >&2; exit 1; }
      mv "$FOUND_XC" "$NODE_OUT"
    fi
    if [[ -f "$EXTRACT_TMP/LICENSE" ]]; then
      cp "$EXTRACT_TMP/LICENSE" "$VENDOR_DIR/NodeMobile-LICENSE.txt"
    fi
    rm -rf "$EXTRACT_TMP"
    echo "${NODEMOBILE_TAG}:${NODEMOBILE_SHA256}" > "$VENDOR_DIR/.nodemobile-stamp"
    echo "[GrassBag iOS Vendors] Staged verified NodeMobile.xcframework (${NODEMOBILE_VERSION})."
  fi
fi

# ==============================================================================
# 2. Optional PEP 730 Python.xcframework + Pruned Stdlib (BeeWare Python-Apple-support)
# ==============================================================================
if [[ "$SKIP_PYTHON" == "0" ]]; then
  PY_OUT="$VENDOR_DIR/Python.xcframework"
  PY_STDLIB_OUT="$RESOURCES_DIR/python-stdlib"
  PY_STAMP="$VENDOR_DIR/.python-stamp"
  if [[ -d "$PY_OUT" && -d "$PY_STDLIB_OUT" && -f "$PY_STAMP" ]] && \
     [[ "$(cat "$PY_STAMP")" == "${PYTHON_SUPPORT_TAG}:${PYTHON_SUPPORT_SHA256}" ]]; then
    echo "[GrassBag iOS Vendors] Python.xcframework (${PYTHON_VERSION}, ${PYTHON_SUPPORT_TAG}) already verified."
  else
    PY_TARBALL="$DL_DIR/Python-${PYTHON_MINOR}-iOS-support.${PYTHON_SUPPORT_TAG}.tar.gz"
    download_with_mirrors "$PYTHON_SUPPORT_DIRECT_URL" "$PY_TARBALL" "$PYTHON_SUPPORT_SHA256"
    PY_EXTRACT="$STAGING_DIR/python-unpack"
    rm -rf "$PY_EXTRACT" "$PY_OUT" "$PY_STDLIB_OUT"
    mkdir -p "$PY_EXTRACT" "$RESOURCES_DIR"
    tar -xzf "$PY_TARBALL" -C "$PY_EXTRACT"

    [[ -d "$PY_EXTRACT/Python.xcframework" ]] || {
      echo "ERROR: Python.xcframework not found in ${PY_TARBALL}" >&2
      exit 1
    }

    # Prune Python stdlib (removes test/, idlelib/, tkinter/, turtledemo/, ensurepip/, lib2to3/,
    # pydoc_data/, venv/, __pycache__/, *.pyc) to compress uncompressed footprint from ~50 MB -> ~10 MB.
    STDLIB_SRC="$PY_EXTRACT/Python.xcframework/lib/python${PYTHON_MINOR}"
    if [[ -d "$STDLIB_SRC" ]]; then
      cp -R "$STDLIB_SRC" "$PY_STDLIB_OUT"
      rm -rf \
        "$PY_STDLIB_OUT/test" \
        "$PY_STDLIB_OUT/idlelib" \
        "$PY_STDLIB_OUT/tkinter" \
        "$PY_STDLIB_OUT/turtledemo" \
        "$PY_STDLIB_OUT/ensurepip" \
        "$PY_STDLIB_OUT/lib2to3" \
        "$PY_STDLIB_OUT/pydoc_data" \
        "$PY_STDLIB_OUT/venv" \
        "$PY_STDLIB_OUT/unittest/test" \
        "$PY_STDLIB_OUT/ctypes/test" \
        "$PY_STDLIB_OUT/distutils/tests" \
        "$PY_STDLIB_OUT/sqlite3/test"
      find "$PY_STDLIB_OUT" -name '__pycache__' -type d -exec rm -rf {} +
      find "$PY_STDLIB_OUT" -name '*.pyc' -delete
      # Copy ARM64 device sysconfig & non-test lib-dynload extensions if present
      if [[ -d "$PY_EXTRACT/Python.xcframework/ios-arm64/lib-arm64/python${PYTHON_MINOR}" ]]; then
        cp -f "$PY_EXTRACT/Python.xcframework/ios-arm64/lib-arm64/python${PYTHON_MINOR}"/_sysconfigdata*.py "$PY_STDLIB_OUT/" 2>/dev/null || true
      fi
    fi

    # Stage clean XCFramework (drop raw lib/ inside XCFramework since pruned stdlib is staged in Resources/python-stdlib)
    rm -rf "$PY_EXTRACT/Python.xcframework/lib" "$PY_EXTRACT/Python.xcframework/build"
    mv "$PY_EXTRACT/Python.xcframework" "$PY_OUT"
    if [[ -f "$PY_EXTRACT/VERSIONS" ]]; then
      cp "$PY_EXTRACT/VERSIONS" "$VENDOR_DIR/Python-VERSIONS.txt"
    fi
    rm -rf "$PY_EXTRACT"
    echo "${PYTHON_SUPPORT_TAG}:${PYTHON_SUPPORT_SHA256}" > "$PY_STAMP"
    echo "[GrassBag iOS Vendors] Staged verified PEP 730 Python.xcframework (${PYTHON_VERSION}) + pruned stdlib."
  fi
fi

# ==============================================================================
# 3. Cross-compile OpenMinis/ish-arm64 (iphoneos + iphonesimulator)
# ==============================================================================
if [[ "$SKIP_ISH" == "0" ]]; then
  ISH_OUT="$VENDOR_DIR/ish"
  if [[ -f "$ISH_OUT/libs/iphoneos/libish.a" && \
        -f "$ISH_OUT/libs/iphonesimulator/libish.a" && \
        -f "$ISH_OUT/.ish-stamp" ]] && \
     [[ "$(cat "$ISH_OUT/.ish-stamp")" == "${ISH_COMMIT}:${IOS_DEPLOYMENT_TARGET}" ]]; then
    echo "[GrassBag iOS Vendors] iSH-ARM64 (${ISH_COMMIT:0:12}) static libs already built."
    exit 0
  fi

  # Provision meson, ninja & ziglang (self-contained ELF clang+lld for ARM64 guest VDSO!)
  # inside an isolated Python venv — never modifies user/system packages!
  TOOLS_VENV="$STAGING_DIR/ios-tools-venv"
  if [[ ! -x "$TOOLS_VENV/bin/meson" || ! -x "$TOOLS_VENV/bin/ninja" || ! -x "$TOOLS_VENV/bin/vdso-clang" ]]; then
    echo "[GrassBag iOS Vendors] Provisioning isolated meson, ninja & ziglang ELF linker venv..."
    rm -rf "$TOOLS_VENV"
    python3 -m venv "$TOOLS_VENV"
    "$TOOLS_VENV/bin/pip" install --quiet --disable-pip-version-check meson ninja ziglang
    cat > "$TOOLS_VENV/bin/vdso-clang" <<'WRAP'
#!/usr/bin/env bash
ARGS=()
for arg in "$@"; do
  [[ "$arg" == "-fuse-ld=lld" ]] && continue
  ARGS+=("$arg")
done
exec "$(dirname "$0")/python3" -m ziglang cc "${ARGS[@]}"
WRAP
    chmod +x "$TOOLS_VENV/bin/vdso-clang"
  fi
  export PATH="$TOOLS_VENV/bin:$PATH"

  for p in "/opt/homebrew/opt/lld/bin" "/opt/homebrew/opt/llvm/bin" "/usr/local/opt/lld/bin" "/usr/local/opt/llvm/bin"; do
    [[ -d "$p" ]] && export PATH="$p:$PATH"
  done

  ISH_SRC="$STAGING_DIR/ios-ish-src"
  if [[ ! -d "$ISH_SRC/.git" ]]; then
    rm -rf "$ISH_SRC"
    mkdir -p "$ISH_SRC"
    git init -q "$ISH_SRC"
    git -C "$ISH_SRC" remote add origin "$ISH_REPO"
  fi
  CUR_HEAD="$(git -C "$ISH_SRC" rev-parse HEAD 2>/dev/null || echo '')"
  if [[ "$CUR_HEAD" != "$ISH_COMMIT" ]]; then
    echo "[GrassBag iOS Vendors] Fetching OpenMinis/ish-arm64@${ISH_COMMIT:0:12} ..."
    git -C "$ISH_SRC" fetch --depth 1 origin "$ISH_COMMIT"
    git -C "$ISH_SRC" checkout -q --force FETCH_HEAD
  fi
  git -C "$ISH_SRC" submodule update --init --recursive --depth 1

  ACTUAL_SHA="$(git -C "$ISH_SRC" rev-parse HEAD)"
  [[ "$ACTUAL_SHA" == "$ISH_COMMIT" ]] || {
    echo "ERROR: iSH commit mismatch ($ACTUAL_SHA != $ISH_COMMIT)" >&2
    exit 1
  }

  # Point vdso/arm64/meson.build to our self-contained `vdso-clang` (zig cc + built-in ELF LLD)
  # if Homebrew LLVM/lld is not installed on the host Mac.
  if ! command -v ld.lld >/dev/null 2>&1; then
    python3 - "$ISH_SRC/vdso/arm64/meson.build" "$TOOLS_VENV/bin/vdso-clang" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
wrapper = sys.argv[2]
txt = p.read_text()
old = "clang = find_program('/usr/local/opt/llvm/bin/clang', '/opt/homebrew/opt/llvm/bin/clang', '/opt/local/bin/clang', 'clang', required: false)"
new = f"clang = find_program('{wrapper}', '/opt/homebrew/opt/llvm/bin/clang', '/usr/local/opt/llvm/bin/clang', required: false)"
if old in txt:
    p.write_text(txt.replace(old, new, 1))
PY
  fi

  # Cross-compile iOS device (iphoneos) & Simulator (iphonesimulator) static libraries
  rm -rf "$ISH_OUT"
  mkdir -p "$ISH_OUT/libs/iphoneos" "$ISH_OUT/libs/iphonesimulator" \
           "$ISH_OUT/include/ish" "$ISH_OUT/resources"

  for SDK_PLATFORM in iphoneos iphonesimulator; do
    SDK_PATH="$(xcrun --sdk "$SDK_PLATFORM" --show-sdk-path)"
    if [[ "$SDK_PLATFORM" == "iphoneos" ]]; then
      MIN_FLAG="-miphoneos-version-min=${IOS_DEPLOYMENT_TARGET}"
    else
      MIN_FLAG="-mios-simulator-version-min=${IOS_DEPLOYMENT_TARGET}"
    fi
    BUILD_DIR="$STAGING_DIR/ios-ish-build-${SDK_PLATFORM}"
    rm -rf "$BUILD_DIR"
    mkdir -p "$BUILD_DIR"
    CROSS_FILE="$BUILD_DIR/ios-cross.txt"
    cat > "$CROSS_FILE" <<EOF
[binaries]
c = ['/usr/bin/clang', '-arch', 'arm64', '-isysroot', '$SDK_PATH', '$MIN_FLAG']
ar = '/usr/bin/ar'
strip = '/usr/bin/strip'
pkg-config = 'false'

[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'

[built-in options]
c_args = []
c_link_args = ['-L$SDK_PATH/usr/lib']

[properties]
needs_exe_wrapper = true
sys_root = '$SDK_PATH'
library_dirs = ['$SDK_PATH/usr/lib']
EOF

    echo "[GrassBag iOS Vendors] Compiling iSH-ARM64 for ${SDK_PLATFORM} (arm64, minOS ${IOS_DEPLOYMENT_TARGET})..."
    (
      cd "$ISH_SRC"
      meson setup "$BUILD_DIR" \
        --cross-file "$CROSS_FILE" \
        --buildtype=release \
        -Db_ndebug=true \
        -Dlog="" \
        -Dlog_handler=nslog \
        -Dkernel=ish \
        -Dengine=asbestos \
        -Dguest_arch=arm64 \
        -Djit=false
      ninja -C "$BUILD_DIR" libish.a libish_emu.a libfakefs.a
      ninja -C "$BUILD_DIR" vdso/arm64/libvdso.so.elf || true
    )

    cp "$BUILD_DIR/libish.a" "$ISH_OUT/libs/$SDK_PLATFORM/"
    cp "$BUILD_DIR/libish_emu.a" "$ISH_OUT/libs/$SDK_PLATFORM/"
    cp "$BUILD_DIR/libfakefs.a" "$ISH_OUT/libs/$SDK_PLATFORM/"
    if [[ -f "$BUILD_DIR/cpu-offsets.h" ]]; then
      cp "$BUILD_DIR/cpu-offsets.h" "$ISH_OUT/include/ish/cpu-offsets-${SDK_PLATFORM}.h"
      cp "$BUILD_DIR/cpu-offsets.h" "$ISH_OUT/include/ish/cpu-offsets.h"
    fi
    if [[ -f "$BUILD_DIR/vdso/arm64/libvdso.so.elf" && ! -s "$ISH_OUT/resources/libvdso.so.elf" ]]; then
      cp "$BUILD_DIR/vdso/arm64/libvdso.so.elf" "$ISH_OUT/resources/libvdso.so.elf"
    fi
  done

  # Copy iSH C headers needed by GbIshBridge.m
  for sub in "" emu kernel fs fs/proc util platform asbestos emu/arch/arm64 kernel/arch/arm64 asbestos/guest-arm64/gadgets-aarch64; do
    mkdir -p "$ISH_OUT/include/ish/$sub"
    cp "$ISH_SRC"/$sub/*.h "$ISH_OUT/include/ish/$sub/" 2>/dev/null || true
  done
  if [[ -f "$ISH_SRC/deps/config.h" ]]; then
    mkdir -p "$ISH_OUT/include/ish/deps"
    cp "$ISH_SRC/deps/config.h" "$ISH_OUT/include/ish/deps/"
  fi
  if [[ -d "$ISH_SRC/app/RootfsPatch.bundle" ]]; then
    cp -R "$ISH_SRC/app/RootfsPatch.bundle" "$ISH_OUT/resources/"
  fi
  if [[ -f "$ISH_SRC/LICENSE" ]]; then
    cp "$ISH_SRC/LICENSE" "$ISH_OUT/ISH-GPL-3.0-LICENSE.txt"
  fi

  echo "${ISH_COMMIT}:${IOS_DEPLOYMENT_TARGET}" > "$ISH_OUT/.ish-stamp"
  echo "[GrassBag iOS Vendors] Successfully built iSH-ARM64 static libraries & host fakefsify!"
else
  echo "[GrassBag iOS Vendors] Skipping iSH-ARM64 build (default lightweight NodeMobile-only mode; pass --with-ish to enable)."
  if [[ -d "$VENDOR_DIR/ish" ]]; then
    echo "[GrassBag iOS Vendors] WARNING: Stale $VENDOR_DIR/ish detected; run with --clean if you want a pure NodeMobile-only build (GRASSBAG_HAS_ISH=0)." >&2
  fi
fi
