#!/usr/bin/env bash
# Build reproducible Ubuntu 24.04 (noble) ARM64 ADB package overlay (`adb-arm64.gbag`)
# containing real Android Platform Tools `adb` (1:34.0.4) and its complete shared-library
# closure (`android-libbase`, `android-libboringssl`, `android-libcutils`, `android-liblog`,
# `android-libziparchive`, `libbrotli1`, `libprotobuf32t64`, `libusb-1.0-0`, `libbsd0`, `liblz4-1`).
#
# Pre-installed into `base-arm64.gbag` during `--full` runtime releases AND bundled as a
# fast ~2.3 MB atomic overlay (`adb-arm64.gbag`) inside APK updates so existing containers
# receive `adb` automatically on app update without re-downloading the 75 MB base rootfs.
set -euo pipefail
export COPYFILE_DISABLE=1

OUT_TAR="${1:-}"
CACHE_DIR="${2:-}"

if [[ -z "$OUT_TAR" ]]; then
  echo "Usage: $0 <output-adb-arm64.gbag> [cache-dir]" >&2
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
CACHE_DIR="${CACHE_DIR:-$ROOT_DIR/runtime/.staging/dl/adb-noble-arm64}"
mkdir -p "$CACHE_DIR" "$(dirname "$OUT_TAR")"

MIRRORS=(
  "https://ports.ubuntu.com/ubuntu-ports"
  "https://mirrors.edge.kernel.org/ubuntu-ports"
  "https://mirrors.tuna.tsinghua.edu.cn/ubuntu-ports"
  "https://mirrors.aliyun.com/ubuntu-ports"
)

# Immutable Ubuntu 24.04 (noble GA pocket) ARM64 .deb packages + exact SHA-256 digests:
# Format: <package_filename>|<pool_rel_path>|<sha256>
PACKAGES=(
  "adb_34.0.4-1build3_arm64.deb|pool/universe/a/android-platform-tools/adb_34.0.4-1build3_arm64.deb|17433097fd151c47a95de2f7b45c3b683cde0a14d2b1e21251744075e71a1bcd"
  "android-sdk-platform-tools-common_28.0.2+9_all.deb|pool/universe/a/android-sdk-meta/android-sdk-platform-tools-common_28.0.2+9_all.deb|689be78d138e7f476f53e92b6326e1796cfff1af4e46920c24a2dc50efe697da"
  "android-libbase_34.0.4-1build3_arm64.deb|pool/universe/a/android-platform-tools/android-libbase_34.0.4-1build3_arm64.deb|0d764f726449e35b4a861b056d661da6526ef8b7d3403fc8d11836e63a9ac6d6"
  "android-libboringssl_14.0.0+r11-4build1_arm64.deb|pool/universe/a/android-platform-external-boringssl/android-libboringssl_14.0.0+r11-4build1_arm64.deb|ebf7531fe6347a2c802b8f861872d7a2d0322d3102ea7fadf06977f66ae2653a"
  "android-libcutils_34.0.4-1build3_arm64.deb|pool/universe/a/android-platform-tools/android-libcutils_34.0.4-1build3_arm64.deb|6888e9ed1722b63e1c8dd4656927da299b291ad83d141451f6e6394f9d7b0071"
  "android-liblog_34.0.4-1build3_arm64.deb|pool/universe/a/android-platform-tools/android-liblog_34.0.4-1build3_arm64.deb|81e9bcec0986b8111f63617fc226d3690ed90cca61af27b57750fd1ec65e994b"
  "android-libziparchive_34.0.4-1build3_arm64.deb|pool/universe/a/android-platform-tools/android-libziparchive_34.0.4-1build3_arm64.deb|c924e3e4fd363cb0889ce977d2f1716c63532b17bc5f55f8a78d20496b4014a6"
  "libbrotli1_1.1.0-2build2_arm64.deb|pool/main/b/brotli/libbrotli1_1.1.0-2build2_arm64.deb|cabf3462d908e72f2e594f19ae87c581c4614f099947e38fbd865bf8eae27014"
  "libprotobuf32t64_3.21.12-8.2build1_arm64.deb|pool/main/p/protobuf/libprotobuf32t64_3.21.12-8.2build1_arm64.deb|c35f528c08499f75c2e721114657d12cdf08455ff6e1b49bc3c630865f2175e8"
  "libusb-1.0-0_1.0.27-1_arm64.deb|pool/main/libu/libusb-1.0/libusb-1.0-0_1.0.27-1_arm64.deb|c8c34ef4385b6be34fe94aabd4de06c7bbd5ae617e80e9306f412f4c979aa5e4"
  "libbsd0_0.12.1-1build1_arm64.deb|pool/main/libb/libbsd/libbsd0_0.12.1-1build1_arm64.deb|6200ae28cdd976f9bf98571e4f7d49f9c632cfbc7eba241a3fed0f21ec8fe3ca"
  "liblz4-1_1.9.4-1build1_arm64.deb|pool/main/l/lz4/liblz4-1_1.9.4-1build1_arm64.deb|ca49b1a29c5fc04533248d9bbe1b7fca75e38f6b9e808683a62b569541ef9d98"
)

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

fetch_deb() {
  local filename="$1"
  local rel_path="$2"
  local expected_sha="$3"
  local target="$CACHE_DIR/$filename"

  if [[ -f "$target" ]]; then
    local cur_sha
    cur_sha="$(sha256_file "$target")"
    if [[ "$cur_sha" == "$expected_sha" ]]; then
      return 0
    fi
    rm -f "$target"
  fi

  local tmp="${target}.part.$$"
  for mirror in "${MIRRORS[@]}"; do
    local url="${mirror%/}/${rel_path}"
    if curl -fsSL --connect-timeout 10 --max-time 60 --retry 2 "$url" -o "$tmp" 2>/dev/null; then
      local dl_sha
      dl_sha="$(sha256_file "$tmp")"
      if [[ "$dl_sha" == "$expected_sha" ]]; then
        mv "$tmp" "$target"
        return 0
      fi
      echo "[GrassBag ADB] SHA-256 mismatch from $url (expected $expected_sha, got $dl_sha), trying next mirror..." >&2
      rm -f "$tmp"
    fi
  done

  rm -f "$tmp"
  echo "ERROR: Failed to download verified $filename from all Ubuntu Ports mirrors" >&2
  return 1
}

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
STAGE_DIR="$WORK_DIR/stage"
mkdir -p "$STAGE_DIR"

for entry in "${PACKAGES[@]}"; do
  IFS='|' read -r fname rel sha <<< "$entry"
  fetch_deb "$fname" "$rel" "$sha"
  deb_path="$CACHE_DIR/$fname"

  if command -v dpkg-deb >/dev/null 2>&1; then
    dpkg-deb -x "$deb_path" "$STAGE_DIR"
  else
    pkg_tmp="$WORK_DIR/pkg"
    rm -rf "$pkg_tmp"
    mkdir -p "$pkg_tmp"
    (
      cd "$pkg_tmp"
      ar -x "$deb_path"
      data_archive="$(ls data.tar* | head -n 1)"
      if [[ -z "$data_archive" ]]; then
        echo "ERROR: No data.tar* found in $fname" >&2
        exit 1
      fi
      tar -xf "$data_archive" -C "$STAGE_DIR"
    )
  fi
done

# Normalize merged-/usr (`lib/*` -> `usr/lib/*`) so overlay extraction into Ubuntu 24.04 rootfs
# never collides with `/lib -> usr/lib` root symlink.
if [[ -d "$STAGE_DIR/lib" && ! -L "$STAGE_DIR/lib" ]]; then
  mkdir -p "$STAGE_DIR/usr/lib"
  cp -a "$STAGE_DIR/lib/." "$STAGE_DIR/usr/lib/"
  rm -rf "$STAGE_DIR/lib"
fi

# Strip bulky docs/manpages/lintian metadata while keeping copyright & bash completions.
rm -rf \
  "$STAGE_DIR/usr/share/man" \
  "$STAGE_DIR/usr/share/info" \
  "$STAGE_DIR/usr/share/lintian" \
  "$STAGE_DIR/lib/udev"
find "$STAGE_DIR/usr/share/doc" -type f ! -name "copyright" -delete 2>/dev/null || true
find "$STAGE_DIR/usr/share/doc" -type l -delete 2>/dev/null || true

# Verify real ARM64 adb ELF binary & usr/bin/adb entry exist before packaging.
if [[ ! -f "$STAGE_DIR/usr/lib/android-sdk/platform-tools/adb" ]]; then
  echo "ERROR: Missing usr/lib/android-sdk/platform-tools/adb in staged overlay" >&2
  exit 1
fi
chmod 0755 "$STAGE_DIR/usr/lib/android-sdk/platform-tools/adb"
mkdir -p "$STAGE_DIR/usr/bin"
ln -snf ../lib/android-sdk/platform-tools/adb "$STAGE_DIR/usr/bin/adb"

# Stamp pre-installed ADB toolkit marker inside container rootfs.
mkdir -p "$STAGE_DIR/usr/lib/android-sdk/platform-tools"
cat > "$STAGE_DIR/usr/lib/android-sdk/platform-tools/.grassbag-adb-release" <<'EOF'
package=adb
version=1:34.0.4-1build3
arch=arm64
distro=ubuntu-24.04
EOF

TAR_CREATE_FLAGS=()
if tar --version 2>/dev/null | grep -qi gnu; then
  TAR_CREATE_FLAGS=(--owner=0 --group=0 --numeric-owner)
fi

TMP_OUT="${OUT_TAR}.tmp.$$"
tar ${TAR_CREATE_FLAGS[@]+"${TAR_CREATE_FLAGS[@]}"} -C "$STAGE_DIR" -czf "$TMP_OUT" .
mv "$TMP_OUT" "$OUT_TAR"
