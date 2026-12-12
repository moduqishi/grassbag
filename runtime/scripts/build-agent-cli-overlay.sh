#!/usr/bin/env bash
# Build reproducible Ubuntu 24.04 (noble) ARM64 Agent CLI Toolkit overlay (`agent-cli-arm64.gbag`)
# containing the essential CLI utilities AI agents rely on daily, with complete self-contained
# shared-library closure against Ubuntu 24.04.5 `ubuntu-base`:
#   - Compression & archives: zstd (unzstd/zstdcat/pzstd), xz-utils (xz/unxz), bzip2, lz4, zip, unzip
#   - Search, VCS & files:    ripgrep (rg), fd-find (fd/fdfind), git (core C + HTTPS/SSH), file,
#                             tree, patch, less, xxd, bsdextrautils (hexdump/column/rev)
#   - Data & editing:         jq, sqlite3, bc, nano
#   - Network & diagnostics:  curl, wget, openssh-client (ssh/scp/sftp/ssh-keygen), netcat-openbsd
#                             (nc), net-tools (netstat/ifconfig), iproute2 (ip/ss), lsof, rsync,
#                             psmisc (pstree/killall/fuser), iputils-ping (ping), time
#
# Pre-installed into `base-arm64.gbag` during `--full` runtime releases AND bundled as an
# atomic overlay (`agent-cli-arm64.gbag`) inside APK updates so existing containers receive
# every CLI tool automatically on app update without re-downloading `base-arm64.gbag` or running apt.
set -euo pipefail
export COPYFILE_DISABLE=1

OUT_TAR="${1:-}"
CACHE_DIR="${2:-}"

if [[ -z "$OUT_TAR" ]]; then
  echo "Usage: $0 <output-agent-cli-arm64.gbag> [cache-dir]" >&2
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
CACHE_DIR="${CACHE_DIR:-$ROOT_DIR/runtime/.staging/dl/agent-cli-noble-arm64}"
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
  "bc_1.07.1-3ubuntu4_arm64.deb|pool/main/b/bc/bc_1.07.1-3ubuntu4_arm64.deb|8ed29bb2187f2da419533a295db2aad5c94ad554e760bc96f63bc15553b01d91"
  "bsdextrautils_2.39.3-9ubuntu6_arm64.deb|pool/main/u/util-linux/bsdextrautils_2.39.3-9ubuntu6_arm64.deb|c9a517c63bcdca35438efc241aab9a9a662a66c4be5e82a23f18620f6807d1d0"
  "bzip2_1.0.8-5.1_arm64.deb|pool/main/b/bzip2/bzip2_1.0.8-5.1_arm64.deb|beb46a881ba69d7566f76049ae51ef6ed4ce5ebfa6282e58e729d74cf8304dc9"
  "curl_8.5.0-2ubuntu10_arm64.deb|pool/main/c/curl/curl_8.5.0-2ubuntu10_arm64.deb|0702def7b063d95208f060aafc9c04102ca805ee6a10008e42b9dee2b3f236c7"
  "fd-find_9.0.0-1_arm64.deb|pool/universe/r/rust-fd-find/fd-find_9.0.0-1_arm64.deb|5c739d4fb19ca7625ee518d83f764ad6720b96b5e3a7a5c4f5b9f603228195d4"
  "file_5.45-3build1_arm64.deb|pool/main/f/file/file_5.45-3build1_arm64.deb|aaced56de3dfca0c9a9b6bd4b80b45dcc8d712d02e213ae1fce5f0c8cfdffb28"
  "git_2.43.0-1ubuntu7_arm64.deb|pool/main/g/git/git_2.43.0-1ubuntu7_arm64.deb|583889dc368369b2888c0c53c96b8e3f8fca74d5f9dcba5948dcfc96fee4278b"
  "iproute2_6.1.0-1ubuntu6_arm64.deb|pool/main/i/iproute2/iproute2_6.1.0-1ubuntu6_arm64.deb|2e1c92f23f82f85454900335e857939fa31d87eecce7c81ded680e8779228e74"
  "iputils-ping_20240117-1build1_arm64.deb|pool/main/i/iputils/iputils-ping_20240117-1build1_arm64.deb|f60822f9c13027f1266bdbe05cb1606ef4e694ea89529e8355d7604074bbe656"
  "jq_1.7.1-3build1_arm64.deb|pool/main/j/jq/jq_1.7.1-3build1_arm64.deb|5d41870b5e22674b0919078c101894cbc1b29a9dfb4d0b234d41b9effc9f8ce0"
  "less_590-2ubuntu2_arm64.deb|pool/main/l/less/less_590-2ubuntu2_arm64.deb|e3952081e47f611e911484d5ed1e620cafbc89a22219f54af6307bb46338d6f3"
  "libbpf1_1.3.0-2build2_arm64.deb|pool/main/libb/libbpf/libbpf1_1.3.0-2build2_arm64.deb|bd7e0d87cdf6363691abd7b4470b5e43dc8cb91b874f054f6efd9421a7a88099"
  "libbrotli1_1.1.0-2build2_arm64.deb|pool/main/b/brotli/libbrotli1_1.1.0-2build2_arm64.deb|cabf3462d908e72f2e594f19ae87c581c4614f099947e38fbd865bf8eae27014"
  "libbsd0_0.12.1-1build1_arm64.deb|pool/main/libb/libbsd/libbsd0_0.12.1-1build1_arm64.deb|6200ae28cdd976f9bf98571e4f7d49f9c632cfbc7eba241a3fed0f21ec8fe3ca"
  "libcap2-bin_2.66-5ubuntu2_arm64.deb|pool/main/libc/libcap2/libcap2-bin_2.66-5ubuntu2_arm64.deb|274606669b68336bf54c7098614660b7987fcb906b68a1d23be3c7efdc92c3bb"
  "libcbor0.10_0.10.2-1.2ubuntu2_arm64.deb|pool/main/libc/libcbor/libcbor0.10_0.10.2-1.2ubuntu2_arm64.deb|5350436244647ec206f27e040f71756eb95d44bf79759a54b11f63ea15f87e25"
  "libcurl3t64-gnutls_8.5.0-2ubuntu10_arm64.deb|pool/main/c/curl/libcurl3t64-gnutls_8.5.0-2ubuntu10_arm64.deb|795b9b9700909bc9e15d0d3f1b756bdf1594b9b2f0778ea78a79430bbd60893a"
  "libcurl4t64_8.5.0-2ubuntu10_arm64.deb|pool/main/c/curl/libcurl4t64_8.5.0-2ubuntu10_arm64.deb|6411e90b37dc7cc96dde9efcc08c7a50615a8e10a783d892698d0171cbff8a0d"
  "libedit2_3.1-20230828-1build1_arm64.deb|pool/main/libe/libedit/libedit2_3.1-20230828-1build1_arm64.deb|cf642fec16d86517e0e715520c3a7cdaee650e7ae8a4993f82d0e1e7a5883efb"
  "libelf1t64_0.190-1.1build4_arm64.deb|pool/main/e/elfutils/libelf1t64_0.190-1.1build4_arm64.deb|cac9f6e3b9b0829335d2194d20e92c5003c5033a15676cf9adb9a1495239d45a"
  "libexpat1_2.6.1-2build1_arm64.deb|pool/main/e/expat/libexpat1_2.6.1-2build1_arm64.deb|f6cea0cbe617519480ab3501166eab7092a9a75332cb186c30eee8107da381b9"
  "libfido2-1_1.14.0-1build3_arm64.deb|pool/main/libf/libfido2/libfido2-1_1.14.0-1build3_arm64.deb|3436c52f2f6b1fe5dbaf16b03c022b90a5ee94fffab4e6475d18b025411a4956"
  "libgssapi-krb5-2_1.20.1-6ubuntu2_arm64.deb|pool/main/k/krb5/libgssapi-krb5-2_1.20.1-6ubuntu2_arm64.deb|27d6f3321a5b126ff1cfa76399506bb11e53ac38b5d263c3acdae2452356932d"
  "libjq1_1.7.1-3build1_arm64.deb|pool/main/j/jq/libjq1_1.7.1-3build1_arm64.deb|95d05fa2db72a77721f571e7f89a4a3144927a844e87395c67de1cf54217b248"
  "libk5crypto3_1.20.1-6ubuntu2_arm64.deb|pool/main/k/krb5/libk5crypto3_1.20.1-6ubuntu2_arm64.deb|6b372dcd362202fba55fe40dabc9e6216fb96757b3f908a0056049fd1d3e6706"
  "libkeyutils1_1.6.3-3build1_arm64.deb|pool/main/k/keyutils/libkeyutils1_1.6.3-3build1_arm64.deb|d141e94ed3b32ea6540f2e927a83b3d42cd4378256a1aad60cda583ffdbd78af"
  "libkrb5-3_1.20.1-6ubuntu2_arm64.deb|pool/main/k/krb5/libkrb5-3_1.20.1-6ubuntu2_arm64.deb|45f2427ee2de6006348e6acfc6f104a4624fbe8577275ce7ab6a9a510842cdc3"
  "libkrb5support0_1.20.1-6ubuntu2_arm64.deb|pool/main/k/krb5/libkrb5support0_1.20.1-6ubuntu2_arm64.deb|f24500abe0707ad5f16371e9f511d48923d8378f240afe9caa77a91b4854a95a"
  "libldap2_2.6.7+dfsg-1~exp1ubuntu8_arm64.deb|pool/main/o/openldap/libldap2_2.6.7+dfsg-1~exp1ubuntu8_arm64.deb|296e93e99af40c59050b0b18e51de3e0bf85c713936b4ced9dbede799f61298a"
  "libmagic-mgc_5.45-3build1_arm64.deb|pool/main/f/file/libmagic-mgc_5.45-3build1_arm64.deb|63fc29c62e07d0880e46f6b9453e39e97fa80d133c0688206e6e00b84726ab94"
  "libmagic1t64_5.45-3build1_arm64.deb|pool/main/f/file/libmagic1t64_5.45-3build1_arm64.deb|cf7bba0fb21b38ea2454362d211b83a26da2528e36d90c72390fd5eb43168019"
  "libmnl0_1.0.5-2build1_arm64.deb|pool/main/libm/libmnl/libmnl0_1.0.5-2build1_arm64.deb|9442f15a4bbc6148e527045adaf85c86ae3ffe159176d6a5f3b471b49150e470"
  "libnghttp2-14_1.59.0-1build4_arm64.deb|pool/main/n/nghttp2/libnghttp2-14_1.59.0-1build4_arm64.deb|65ff3fdec8eb72301d652f7d05887c8366a988606d933217e0b50294f012ec87"
  "libonig5_6.9.9-1build1_arm64.deb|pool/main/libo/libonig/libonig5_6.9.9-1build1_arm64.deb|12044a8919f3aae339652bfcd8b424245d6606a6124ae3ce08682485c12b124f"
  "libpopt0_1.19+dfsg-1build1_arm64.deb|pool/main/p/popt/libpopt0_1.19+dfsg-1build1_arm64.deb|7b2d243bb9bcb7348328c5b9f64f267dca67ac37a07f8e43219e64405febe22e"
  "libpsl5t64_0.21.2-1.1build1_arm64.deb|pool/main/libp/libpsl/libpsl5t64_0.21.2-1.1build1_arm64.deb|886d485c74567b855bcd19b6f353a769a08b58c111b2d8275a908a469c15d4bf"
  "libreadline8t64_8.2-4build1_arm64.deb|pool/main/r/readline/libreadline8t64_8.2-4build1_arm64.deb|7f46b2f3ca588cd2f05d2cfb6844017309760b4201105cdfda4b339f9e6c69da"
  "librtmp1_2.4+20151223.gitfa8646d.1-2build7_arm64.deb|pool/main/r/rtmpdump/librtmp1_2.4+20151223.gitfa8646d.1-2build7_arm64.deb|fb771b2743120d9d44ee9989fd485205680976f7bf89f2f1ac5df50238ea1db7"
  "libsasl2-2_2.1.28+dfsg1-5ubuntu3_arm64.deb|pool/main/c/cyrus-sasl2/libsasl2-2_2.1.28+dfsg1-5ubuntu3_arm64.deb|7cce03f3c6731bb8dc22b4b657247b9c6a176d92c21b09fdbfa8ea24e1e50e7e"
  "libsasl2-modules-db_2.1.28+dfsg1-5ubuntu3_arm64.deb|pool/main/c/cyrus-sasl2/libsasl2-modules-db_2.1.28+dfsg1-5ubuntu3_arm64.deb|bf5766523b1035645199962fda669c13130146b7e563a579dff0a8f9a785cb0c"
  "libsqlite3-0_3.45.1-1ubuntu2_arm64.deb|pool/main/s/sqlite3/libsqlite3-0_3.45.1-1ubuntu2_arm64.deb|b71c08ea650c212b2c8fa5bbcef9957e5e85c8f5c484a85cfb8961a8271bf376"
  "libssh-4_0.10.6-2build2_arm64.deb|pool/main/libs/libssh/libssh-4_0.10.6-2build2_arm64.deb|633cbff0912d85db99f50ec7fa2a61bea7a1b3252f5d4ef2a1bb53145f15611c"
  "libtirpc-common_1.3.4+ds-1.1build1_all.deb|pool/main/libt/libtirpc/libtirpc-common_1.3.4+ds-1.1build1_all.deb|212d8873ac952bc68f4cf56d7eaf17566f86f5c7cc4b971899a0c56e174699cc"
  "libtirpc3t64_1.3.4+ds-1.1build1_arm64.deb|pool/main/libt/libtirpc/libtirpc3t64_1.3.4+ds-1.1build1_arm64.deb|576128e2012238110464877112d022165173d5101ec6945ee5075d207ba9300c"
  "libxtables12_1.8.10-3ubuntu2_arm64.deb|pool/main/i/iptables/libxtables12_1.8.10-3ubuntu2_arm64.deb|72cd6add0f8eaaa45f44dd5c0903df083ab3847091d0633b4e46e8f80443718a"
  "lsof_4.95.0-1build3_arm64.deb|pool/main/l/lsof/lsof_4.95.0-1build3_arm64.deb|e9763b2e021a865a38e1c3a5191724b514f4fe918ddb4b890fb6d3e98b589ef1"
  "lz4_1.9.4-1build1_arm64.deb|pool/universe/l/lz4/lz4_1.9.4-1build1_arm64.deb|9a91d7d896f3811da41af6b4ff4c8395bbda418e020b71fdbc283dce0f0ed24f"
  "nano_7.2-2build1_arm64.deb|pool/main/n/nano/nano_7.2-2build1_arm64.deb|865f7492f8bf39e820d3d42a19cda18e5120aec67ff9bcb9a26ddb5cb9e87413"
  "net-tools_2.10-0.1ubuntu4_arm64.deb|pool/main/n/net-tools/net-tools_2.10-0.1ubuntu4_arm64.deb|79e38118878985580cc411577f563d06f0227e5f7b1b37be4ee09aad2bb3dafc"
  "netcat-openbsd_1.226-1ubuntu2_arm64.deb|pool/main/n/netcat-openbsd/netcat-openbsd_1.226-1ubuntu2_arm64.deb|d2ee92a2af9f42729479fdb45f92a7047e07552836a3dd95b158fdcbd2577416"
  "openssh-client_9.6p1-3ubuntu13_arm64.deb|pool/main/o/openssh/openssh-client_9.6p1-3ubuntu13_arm64.deb|089879155e1c67a0895980897400466a60500c9ba9520d1f781cb836d99586d1"
  "patch_2.7.6-7build3_arm64.deb|pool/main/p/patch/patch_2.7.6-7build3_arm64.deb|29c96f8e8cd1f6470c7a13cfd76d4127a977d849f83d616648369fd87c0a6907"
  "psmisc_23.7-1build1_arm64.deb|pool/main/p/psmisc/psmisc_23.7-1build1_arm64.deb|74086ce0601cc29c6c4c3c200c48fc4bacc619cf4bc074d895d6e3f9fd36fc6b"
  "readline-common_8.2-4build1_all.deb|pool/main/r/readline/readline-common_8.2-4build1_all.deb|879bfd7f8a9bc4c0f7cdc777cdd8bc6de5f8c4a2ac80c060322a1b22f13504bb"
  "ripgrep_14.1.0-1_arm64.deb|pool/universe/r/rust-ripgrep/ripgrep_14.1.0-1_arm64.deb|71fe8a5667bc87d2bca175a3426c6ec518e0679cc821d23ae7056de7096f04de"
  "rsync_3.2.7-1ubuntu1_arm64.deb|pool/main/r/rsync/rsync_3.2.7-1ubuntu1_arm64.deb|7e30a9bf69758962a348d04929b396aa5585eb7f115b9f2be6d9c4b3d4b9f584"
  "sqlite3_3.45.1-1ubuntu2_arm64.deb|pool/main/s/sqlite3/sqlite3_3.45.1-1ubuntu2_arm64.deb|a03dab0b9267cfedfcb3dd264157403124c3cd602dd8e69658f4f8d36dfe7794"
  "time_1.9-0.2build1_arm64.deb|pool/main/t/time/time_1.9-0.2build1_arm64.deb|9791f7c86477cc36d0723315915e806903f6676da23385e1011ca1b688897c98"
  "tree_2.1.1-2ubuntu3_arm64.deb|pool/universe/t/tree/tree_2.1.1-2ubuntu3_arm64.deb|e2ccdbbb92be680eee132232b2da4a4955f2652e39798fde6831a3e9b78d584c"
  "unzip_6.0-28ubuntu4_arm64.deb|pool/main/u/unzip/unzip_6.0-28ubuntu4_arm64.deb|d86487038933474265b128366cea64e61e0b99471aa7499ea0173411831736aa"
  "wget_1.21.4-1ubuntu4_arm64.deb|pool/main/w/wget/wget_1.21.4-1ubuntu4_arm64.deb|d6daf4f3f499fb8b82684d4036bcfd99c7822f5b2c8cf1c6729495ee388d005e"
  "xxd_9.1.0016-1ubuntu7_arm64.deb|pool/main/v/vim/xxd_9.1.0016-1ubuntu7_arm64.deb|d81e73324a6aefcff285f0fb71287b0b2999988b3fed43bb0f4bf30529536d56"
  "xz-utils_5.6.1+really5.4.5-1_arm64.deb|pool/main/x/xz-utils/xz-utils_5.6.1+really5.4.5-1_arm64.deb|9d06fa1422724c3a4764491826e4cb9a6196e36389519aac32fa3622ba223dae"
  "zip_3.0-13build1_arm64.deb|pool/main/z/zip/zip_3.0-13build1_arm64.deb|7b5af36fbf287221ea21aa08817f139b6ef463c07aeb2dc0e4233d2272b0c64c"
  "zstd_1.5.5+dfsg2-2build1_arm64.deb|pool/main/libz/libzstd/zstd_1.5.5+dfsg2-2build1_arm64.deb|e054f8bf2c8b3f1d82a1e87352c1cb6f62887aac22a88b55f7dd715567f74bfd"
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
      echo "[GrassBag AgentCLI] SHA-256 mismatch from $url (expected $expected_sha, got $dl_sha), trying next mirror..." >&2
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

# Normalize merged-/usr (`bin/*`, `sbin/*`, `lib/*`, `lib64/*` -> `usr/*`) so overlay extraction
# into Ubuntu 24.04 rootfs never collides with `/bin -> usr/bin`, `/sbin -> usr/sbin`, `/lib -> usr/lib`.
for d in bin sbin lib lib64; do
  if [[ -d "$STAGE_DIR/$d" && ! -L "$STAGE_DIR/$d" ]]; then
    mkdir -p "$STAGE_DIR/usr/$d"
    cp -a "$STAGE_DIR/$d/." "$STAGE_DIR/usr/$d/"
    rm -rf "$STAGE_DIR/$d"
  fi
done

# Strip bulky docs, manpages, locales, shell completions, systemd units, and unused kernel ATM plugin.
rm -rf   "$STAGE_DIR/usr/share/man"   "$STAGE_DIR/usr/share/info"   "$STAGE_DIR/usr/share/lintian"   "$STAGE_DIR/usr/share/locale"   "$STAGE_DIR/usr/share/apport"   "$STAGE_DIR/usr/share/bash-completion"   "$STAGE_DIR/usr/share/zsh"   "$STAGE_DIR/usr/share/fish"   "$STAGE_DIR/usr/share/bug"   "$STAGE_DIR/usr/share/menu"   "$STAGE_DIR/usr/share/pixmaps"   "$STAGE_DIR/usr/share/doc/git/contrib"   "$STAGE_DIR/usr/lib/systemd"   "$STAGE_DIR/usr/lib/udev"   "$STAGE_DIR/usr/lib/aarch64-linux-gnu/tc/q_atm.so"
find "$STAGE_DIR/usr/share/doc" -type f ! -name "copyright" -delete 2>/dev/null || true
find "$STAGE_DIR/usr/share/doc" -type l -delete 2>/dev/null || true

# Deduplicate identical git ELF binaries across /usr/bin and /usr/lib/git-core via hardlinks
# (saves ~5.3 MiB uncompressed / ~2.4 MiB gzipped while keeping argv[0] & git --exec-path intact).
for gbin in git git-shell scalar; do
  if [[ -f "$STAGE_DIR/usr/lib/git-core/$gbin" && -f "$STAGE_DIR/usr/bin/$gbin" ]]; then
    if cmp -s "$STAGE_DIR/usr/lib/git-core/$gbin" "$STAGE_DIR/usr/bin/$gbin"; then
      ln -f "$STAGE_DIR/usr/lib/git-core/$gbin" "$STAGE_DIR/usr/bin/$gbin"
    fi
  fi
done

# Provide standard Debian alternatives / ergonomic CLI symlinks omitted when extracting .debs directly.
mkdir -p "$STAGE_DIR/usr/bin"
[[ -e "$STAGE_DIR/usr/bin/fdfind" && ! -e "$STAGE_DIR/usr/bin/fd" ]] && ln -snf fdfind "$STAGE_DIR/usr/bin/fd"
[[ -e "$STAGE_DIR/usr/bin/nc.openbsd" && ! -e "$STAGE_DIR/usr/bin/nc" ]] && ln -snf nc.openbsd "$STAGE_DIR/usr/bin/nc"
[[ -e "$STAGE_DIR/usr/bin/nc.openbsd" && ! -e "$STAGE_DIR/usr/bin/netcat" ]] && ln -snf nc.openbsd "$STAGE_DIR/usr/bin/netcat"

# Verify essential ARM64 executables exist before packaging.
REQUIRED_BINS=(
  zstd xz bzip2 lz4 zip unzip
  rg fdfind fd git file tree patch less xxd hexdump column
  jq sqlite3 bc nano
  curl wget ssh scp ssh-keygen nc netstat ip ss lsof rsync pstree ping time
)
for b in "${REQUIRED_BINS[@]}"; do
  if [[ ! -e "$STAGE_DIR/usr/bin/$b" && ! -L "$STAGE_DIR/usr/bin/$b" ]]; then
    echo "ERROR: Missing usr/bin/$b in staged Agent CLI overlay" >&2
    exit 1
  fi
done

# Stamp pre-installed Agent CLI toolkit marker inside container rootfs.
mkdir -p "$STAGE_DIR/usr/share/grassbag"
cat > "$STAGE_DIR/usr/share/grassbag/agent-cli-release" <<'EOF'
package=grassbag-agent-cli
version=2026.12-r1
arch=arm64
distro=ubuntu-24.04
tools=zstd,xz,bzip2,lz4,zip,unzip,rg,fd,git,file,tree,patch,less,xxd,hexdump,column,jq,sqlite3,bc,nano,curl,wget,ssh,scp,nc,netstat,ip,ss,lsof,rsync,pstree,ping,time
EOF

TAR_CREATE_FLAGS=()
if tar --version 2>/dev/null | grep -qi gnu; then
  TAR_CREATE_FLAGS=(--owner=0 --group=0 --numeric-owner)
fi

TMP_OUT="${OUT_TAR}.tmp.$$"
GZIP=-9 tar ${TAR_CREATE_FLAGS[@]+"${TAR_CREATE_FLAGS[@]}"} -C "$STAGE_DIR" -czf "$TMP_OUT" .
mv "$TMP_OUT" "$OUT_TAR"
