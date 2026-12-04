#!/usr/bin/env bash
# Reproducibly cross-compile MIT-licensed tawcroot (`wmww/tawc`) for Android arm64-v8a
# into `app/android/app/src/main/jniLibs/arm64-v8a/libtawcroot.so` using Android NDK.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
NDK_DIR="${ANDROID_NDK_HOME:-$HOME/Library/Android/sdk/ndk/28.2.13676358}"
if [[ ! -d "$NDK_DIR" ]]; then
  NDK_DIR="$(ls -d "$HOME/Library/Android/sdk/ndk/"* 2>/dev/null | sort -V | tail -n 1 || true)"
fi
if [[ ! -d "$NDK_DIR" ]]; then
  echo "ERROR: Android NDK not found. Set ANDROID_NDK_HOME." >&2
  exit 1
fi

export ROOT_DIR NDK_DIR
python3 - <<'PY'
import hashlib, os, platform, shutil, subprocess, sys, tempfile, urllib.request, zipfile
from pathlib import Path

ROOT = Path(os.environ["ROOT_DIR"])
NDK = Path(os.environ["NDK_DIR"])
host_tag = {"darwin": "darwin-x86_64", "linux": "linux-x86_64"}.get(sys.platform, "darwin-x86_64")
CLANG = NDK / "toolchains/llvm/prebuilt" / host_tag / "bin/clang"
STRIP = NDK / "toolchains/llvm/prebuilt" / host_tag / "bin/llvm-strip"
assert CLANG.is_file(), f"missing clang at {CLANG}"

CACHE = ROOT / "runtime/.staging/dl"
CACHE.mkdir(parents=True, exist_ok=True)
COMMIT = "a49a4075228f4801dadc1eee584aed33fe8ea4ce"
WANT_SHA = "74487243bde86c303e786e79cd4a13e98c3279cae4ab7725dcf5fa51c0b530c1"
ZIP_PATH = CACHE / f"tawc-{COMMIT}.zip"
if not ZIP_PATH.exists():
    print(f"[tawcroot] downloading wmww/tawc@{COMMIT[:12]}...")
    urllib.request.urlretrieve(f"https://github.com/wmww/tawc/archive/{COMMIT}.zip", ZIP_PATH)
got_sha = hashlib.sha256(ZIP_PATH.read_bytes()).hexdigest()
assert got_sha == WANT_SHA, f"SHA-256 mismatch: {got_sha} != {WANT_SHA}"

SOURCES = [
    "src/main.c","src/io.c","src/strings.c","src/filter.c","src/filter_build.c",
    "src/handler.c","src/dispatch.c","src/rescue.c","src/path.c","src/path_scratch.c",
    "src/path_fold.c","src/path_orchestrate.c","src/path_resolve.c","src/proc_rewrite.c",
    "src/proc_shadow.c","src/identity.c","src/syscalls_fs.c","src/syscalls_fs_legacy.c",
    "src/syscalls_link.c","src/syscalls_stat.c","src/syscalls_xattr.c","src/syscalls_fd.c",
    "src/linkstore.c","src/dirent_filter.c","src/syscalls_control.c","src/chroot.c",
    "src/shm.c","src/signal_shadow.c","src/sigalt.c","src/syscalls_socket.c",
    "src/rtnl_emu.c","src/usercopy.c","src/loader_elf.c","src/loader_map.c",
    "src/loader_stack.c","src/loader_io_prod.c","src/loader_exec.c","src/proctitle.c",
    "src/exec_state.c","src/exec_handler.c","src/syscalls_exec.c","src/supervisor.c",
    "src/arch/aarch64_stub.S","src/arch/aarch64_loader_jump.S",
]

with tempfile.TemporaryDirectory() as tmp:
    tmp_path = Path(tmp)
    prefix = f"tawc-{COMMIT}/"
    with zipfile.ZipFile(ZIP_PATH) as zf:
        for m in zf.infolist():
            if not m.filename.startswith(prefix) or m.is_dir():
                continue
            rel = m.filename[len(prefix):]
            if rel != "LICENSE.MIT" and not rel.startswith(("tawcroot/src/", "tawcroot/include/")):
                continue
            dst = tmp_path / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            with zf.open(m) as src, dst.open("wb") as out:
                shutil.copyfileobj(src, out)

    tawc_dir = tmp_path / "tawcroot"
    path_c = tawc_dir / "src/path.c"
    text = path_c.read_text()
    needle = "\tif (tawcroot_rootfs_fd < 0)    return TAWC_EBADF;\n"
    assert text.count(needle) == 1
    patch = needle + (
        "\tfor (size_t i = 0; i < tawcroot_n_binds; i++) {\n"
        "\t\tconst struct tawcroot_bind *b = &tawcroot_binds[i];\n"
        "\t\tif (b->active && tawc_starts_with(suffix, b->dst) &&\n"
        "\t\t    (suffix[b->dst_len] == 0 || suffix[b->dst_len] == '/'))\n"
        "\t\t\treturn TAWC_ENOENT;\n"
        "\t}\n"
    )
    path_c.write_text(text.replace(needle, patch, 1))

    # Patch link_fallback_v1 in syscalls_link.c so hardlink emulation inside `-b` bind mounts
    # (like `/root/.dsh/attachments/v1/...`) creates RELATIVE symlinks instead of guest-absolute
    # `/root/...` symlinks (which fail with ENOENT in bind mounts where tawcroot's guest symlink
    # resolver does not run), and preserves relative depth when linking from an existing relative
    # symlink (e.g. re-uploading the same file bytes under the same or another filename).
    link_c = tawc_dir / "src/syscalls_link.c"
    link_text = link_c.read_text()
    old_fallback_start = "static long link_fallback_v1(int src_fd, const char *src_suf,"
    old_fallback_end = "\treturn orig_rv;\n}\n"
    s_idx = link_text.find(old_fallback_start)
    assert s_idx >= 0, "link_fallback_v1 start not found"
    e_idx = link_text.find(old_fallback_end, s_idx)
    assert e_idx >= 0, "link_fallback_v1 end not found"
    e_idx += len(old_fallback_end)
    new_fallback = r'''static int path_has_clean_rel_parts(const char *p, size_t len)
{
	size_t i = 0;
	if (!p || len == 0 || p[0] == '/') return 0;
	while (i < len) {
		size_t start = i;
		while (i < len && p[i] != '/') i++;
		size_t clen = i - start;
		if (clen == 0) return 0;
		if (clen == 1 && p[start] == '.') return 0;
		if (clen == 2 && p[start] == '.' && p[start + 1] == '.') return 0;
		if (i < len) {
			i++;
			if (i == len) return 0;
		}
	}
	return 1;
}

static int resolve_rel_path(const char *base_file, const char *rel_target,
			    char *out, size_t cap)
{
	if (!base_file || !rel_target || !rel_target[0] || rel_target[0] == '/')
		return -1;
	size_t base_len = strlen(base_file);
	size_t dir_len = base_len;
	while (dir_len > 0 && base_file[dir_len - 1] != '/') dir_len--;
	if (dir_len > 0) dir_len--;
	if (dir_len > 0 && !path_has_clean_rel_parts(base_file, dir_len))
		return -1;
	if (dir_len + 1 > cap) return -1;
	size_t out_len = dir_len;
	if (out_len > 0) memcpy(out, base_file, out_len);
	out[out_len] = 0;

	const char *p = rel_target;
	while (*p) {
		while (*p == '/') p++;
		if (!*p) break;
		const char *start = p;
		while (*p && *p != '/') p++;
		size_t clen = (size_t)(p - start);
		if (clen == 1 && start[0] == '.') continue;
		if (clen == 2 && start[0] == '.' && start[1] == '.') {
			if (out_len == 0) return -1;
			while (out_len > 0 && out[out_len - 1] != '/') out_len--;
			if (out_len > 0) out_len--;
			out[out_len] = 0;
			continue;
		}
		size_t need = out_len + (out_len > 0 ? 1 : 0) + clen + 1;
		if (need > cap) return -1;
		if (out_len > 0) out[out_len++] = '/';
		memcpy(out + out_len, start, clen);
		out_len += clen;
		out[out_len] = 0;
	}
	return out_len > 0 ? 0 : -1;
}

static int compose_rel_symlink(const char *from_file, const char *to_file,
			       char *out, size_t cap)
{
	if (!from_file || !to_file) return -1;
	size_t from_len = strlen(from_file);
	size_t to_len = strlen(to_file);
	if (!path_has_clean_rel_parts(from_file, from_len) ||
	    !path_has_clean_rel_parts(to_file, to_len))
		return -1;

	size_t from_dir_len = from_len;
	while (from_dir_len > 0 && from_file[from_dir_len - 1] != '/')
		from_dir_len--;
	if (from_dir_len > 0) from_dir_len--;

	size_t fi = 0, ti = 0;
	while (fi < from_dir_len && ti < to_len) {
		size_t fstart = fi;
		while (fi < from_dir_len && from_file[fi] != '/') fi++;
		size_t flen = fi - fstart;

		size_t tstart = ti;
		while (ti < to_len && to_file[ti] != '/') ti++;
		size_t tlen = ti - tstart;

		if (flen != tlen || memcmp(from_file + fstart, to_file + tstart, flen) != 0) {
			fi = fstart;
			ti = tstart;
			break;
		}
		if (fi < from_dir_len && from_file[fi] == '/') fi++;
		if (ti < to_len && to_file[ti] == '/') ti++;
	}

	if (ti >= to_len) return -1;

	size_t pos = 0;
	while (fi < from_dir_len) {
		while (fi < from_dir_len && from_file[fi] != '/') fi++;
		if (fi < from_dir_len && from_file[fi] == '/') fi++;
		if (tawc_str_append(out, cap, &pos, "../")) return -1;
	}
	if (tawc_str_append(out, cap, &pos, to_file + ti)) return -1;
	return pos > 0 ? 0 : -1;
}

static long link_fallback_v1(int src_fd, const char *src_suf,
			     int dst_fd, const char *dst_suf, long orig_rv)
{
	TAWCROOT_PATH_SCRATCH_AUTO(scratch);
	int same_dirfd = (src_fd == dst_fd && src_fd != AT_FDCWD &&
			  src_suf && dst_suf && src_suf[0] && dst_suf[0] &&
			  src_suf[0] != '/' && dst_suf[0] != '/');
	if (same_dirfd) {
		char *raw_link = scratch->buf[0];
		long rn = TAWC_RAW(TAWC_SYS_readlinkat, src_fd, (long)src_suf,
				   (long)raw_link, TAWCROOT_PATH_SCRATCH_SIZE - 1, 0, 0);
		if (rn > 0 && raw_link[0] != '/') {
			raw_link[rn] = 0;
			char *resolved = scratch->buf[1];
			char *dst_rel  = scratch->buf[2];
			if (resolve_rel_path(src_suf, raw_link, resolved,
					     TAWCROOT_PATH_SCRATCH_SIZE) == 0) {
				if (tawc_streq(dst_suf, resolved)) {
					struct stat dst_st;
					if (TAWC_RAW(TAWC_SYS_fstatat, dst_fd, (long)dst_suf,
						     (long)&dst_st, AT_SYMLINK_NOFOLLOW, 0, 0) == 0)
						return TAWC_EEXIST;
					return orig_rv;
				}
				if (compose_rel_symlink(dst_suf, resolved, dst_rel,
							TAWCROOT_PATH_SCRATCH_SIZE) == 0) {
					long se = TAWC_RAW(TAWC_SYS_symlinkat, (long)dst_rel,
							   dst_fd, (long)dst_suf, 0, 0, 0);
					if (se == 0 || se == TAWC_EEXIST) return se;
					return orig_rv;
				}
			}
		}
	}

	long re = TAWC_RAW(TAWC_SYS_renameat2, src_fd, (long)src_suf,
			   dst_fd, (long)dst_suf, RENAME_NOREPLACE, 0);
	if (re == TAWC_EEXIST || re == TAWC_EXDEV) return re;
	if (re) return orig_rv;

	long se = TAWC_EINVAL;
	if (same_dirfd) {
		char *rel_target = scratch->buf[0];
		if (compose_rel_symlink(src_suf, dst_suf, rel_target,
					TAWCROOT_PATH_SCRATCH_SIZE) == 0) {
			se = TAWC_RAW(TAWC_SYS_symlinkat, (long)rel_target,
				      src_fd, (long)src_suf, 0, 0, 0);
		}
	}
	if (se != 0) {
		char *host       = scratch->buf[0];
		char *abs_target = scratch->buf[1];
		long hn = tawcroot_proc_fd_to_host_path(dst_fd, host,
							TAWCROOT_PATH_SCRATCH_SIZE);
		if (hn > 0) {
			size_t pos = (size_t)hn;
			if (!tawc_str_append(host, TAWCROOT_PATH_SCRATCH_SIZE,
					     &pos, "/") &&
			    !tawc_str_append(host, TAWCROOT_PATH_SCRATCH_SIZE,
					     &pos, dst_suf) &&
			    tawcroot_host_path_to_guest_abs(host, pos, abs_target,
							    TAWCROOT_PATH_SCRATCH_SIZE)
				    > 0)
				se = TAWC_RAW(TAWC_SYS_symlinkat, (long)abs_target,
					      src_fd, (long)src_suf, 0, 0, 0);
		}
	}
	if (!se) return 0;
	TAWC_RAW(TAWC_SYS_renameat2, dst_fd, (long)dst_suf,
		 src_fd, (long)src_suf, 0, 0);
	return orig_rv;
}
'''
    link_c.write_text(link_text[:s_idx] + new_fallback + link_text[e_idx:])

    obj_dir = tmp_path / "obj"
    obj_dir.mkdir()
    cflags = [
        "--target=aarch64-linux-android29",
        "-O2", "-fno-strict-aliasing", "-fno-stack-protector",
        "-fvisibility=hidden", "-fno-exceptions",
        "-fno-asynchronous-unwind-tables", "-ffreestanding",
        "-mno-outline-atomics",
        "-Wall", "-Wextra", "-Werror", "-Wframe-larger-than=1024",
        f"-I{tawc_dir / 'include'}",
    ]
    objs = []
    for s in SOURCES:
        o = obj_dir / (s.replace("/", "_") + ".o")
        subprocess.run([str(CLANG)] + cflags + ["-c", str(tawc_dir / s), "-o", str(o)], check=True)
        objs.append(str(o))

    out_so = ROOT / "app/android/app/src/main/jniLibs/arm64-v8a/libtawcroot.so"
    out_so.parent.mkdir(parents=True, exist_ok=True)
    lflags = [
        "--target=aarch64-linux-android29", "-fuse-ld=lld",
        "-static", "-nostdlib", "-nostartfiles", "-Wl,--build-id=none",
        "-Wl,-z,noexecstack", "-Wl,-z,relro", "-Wl,-z,max-page-size=16384",
        "-Wl,--image-base=0x2000000000", "-Wl,-soname,libtawcroot.so",
    ]
    subprocess.run([str(CLANG)] + lflags + objs + ["-o", str(out_so)], check=True)
    subprocess.run([str(STRIP), "--strip-all", str(out_so)], check=True)
    os.chmod(out_so, 0o755)
    shutil.copy2(tmp_path / "LICENSE.MIT", ROOT / "runtime/THIRD_PARTY_TAWCROOT_LICENSE.MIT")
    print(f"[tawcroot] built {out_so} ({out_so.stat().st_size} bytes)")
PY
