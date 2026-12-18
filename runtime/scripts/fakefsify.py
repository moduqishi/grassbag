#!/usr/bin/env python3
"""
Pure-Python iSH `fakefs` builder (`fakefsify.py`).
Converts an Alpine Linux aarch64 `.tar.gz` rootfs archive (plus optional overlay directory)
into an exact iSH `fakefs` directory (`data/` + `meta.db` + `.arch`) matching `tools/fakefs.c`
and `fs/fake-db.h` (`pragma user_version = 3`, `struct ish_stat` `<IIII`).

Works identically on macOS and Linux CI runners with zero `libarchive` native dependency.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path, PurePosixPath
import shutil
import sqlite3
import stat as stat_mod
import struct
import tarfile


def normalize_guest_path(raw: str) -> str | None:
    parts: list[str] = []
    for part in PurePosixPath(raw).parts:
        if part in ("/", ".", ""):
            continue
        if part == "..":
            return None
        parts.append(part)
    return ("/" + "/".join(parts)) if parts else ""


def pack_ish_stat(mode: int, uid: int = 0, gid: int = 0, rdev: int = 0) -> bytes:
    return struct.pack("<IIII", mode & 0xFFFFFFFF, uid & 0xFFFFFFFF, gid & 0xFFFFFFFF, rdev & 0xFFFFFFFF)


def build_fakefs(tar_path: Path, out_dir: Path, overlay_dir: Path | None = None) -> None:
    if out_dir.exists():
        shutil.rmtree(out_dir)
    data_dir = out_dir / "data"
    data_dir.mkdir(parents=True, exist_ok=True)
    db_path = out_dir / "meta.db"

    conn = sqlite3.connect(str(db_path))
    try:
        cur = conn.cursor()
        cur.execute("PRAGMA journal_mode=DELETE;")
        cur.executescript(
            """
            CREATE TABLE meta (id INTEGER UNIQUE DEFAULT 0, db_inode INTEGER);
            INSERT INTO meta (db_inode) VALUES (0);
            CREATE TABLE stats (inode INTEGER PRIMARY KEY, stat BLOB);
            CREATE TABLE paths (path BLOB PRIMARY KEY, inode INTEGER REFERENCES stats(inode));
            CREATE INDEX inode_to_path ON paths (inode, path);
            PRAGMA user_version=3;
            """
        )
        cur.execute("BEGIN;")

        seen_paths: dict[str, int] = {}

        def record_stat_and_path(guest_path: str, mode: int, uid: int = 0, gid: int = 0, rdev: int = 0) -> int:
            blob = pack_ish_stat(mode, uid, gid, rdev)
            path_bytes = guest_path.encode("utf-8")
            if guest_path in seen_paths:
                inode = seen_paths[guest_path]
                cur.execute("UPDATE stats SET stat = ? WHERE inode = ?", (blob, inode))
                return inode
            cur.execute("INSERT INTO stats (stat) VALUES (?)", (blob,))
            inode = int(cur.lastrowid)
            cur.execute("INSERT OR REPLACE INTO paths (path, inode) VALUES (?, ?)", (path_bytes, inode))
            seen_paths[guest_path] = inode
            return inode

        def ensure_parent_dirs(guest_path: str) -> None:
            if not guest_path or guest_path == "/":
                return
            segments = [s for s in guest_path.split("/") if s]
            prefix = ""
            for seg in segments[:-1]:
                prefix = f"{prefix}/{seg}"
                host_target = data_dir / prefix.lstrip("/")
                host_target.mkdir(parents=True, exist_ok=True)
                if prefix not in seen_paths:
                    record_stat_and_path(prefix, stat_mod.S_IFDIR | 0o755, 0, 0, 0)

        # Ensure root entry `""` exists
        record_stat_and_path("", stat_mod.S_IFDIR | 0o755, 0, 0, 0)

        with tarfile.open(tar_path, mode="r:*") as tf:
            for member in tf:
                guest_path = normalize_guest_path(member.name)
                if guest_path is None:
                    continue
                if guest_path == "":
                    record_stat_and_path("", stat_mod.S_IFDIR | (member.mode & 0o7777 or 0o755), member.uid, member.gid, 0)
                    continue

                ensure_parent_dirs(guest_path)
                rel = guest_path.lstrip("/")
                host_path = data_dir / rel

                if member.ischr() or member.isblk() or member.isfifo():
                    # iSH creates /dev nodes dynamically at boot via generic_mknodat
                    continue

                if member.islnk():
                    target_guest = normalize_guest_path(member.linkname)
                    if target_guest is None or target_guest not in seen_paths or target_guest == guest_path:
                        continue
                    src_host = data_dir / target_guest.lstrip("/")
                    if not src_host.exists() or src_host.is_dir():
                        continue
                    if host_path.is_dir() and not host_path.is_symlink():
                        shutil.rmtree(host_path)
                    elif host_path.exists() or host_path.is_symlink():
                        host_path.unlink()
                    os.link(src_host, host_path)
                    cur.execute(
                        "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, ?)",
                        (guest_path.encode("utf-8"), seen_paths[target_guest]),
                    )
                    seen_paths[guest_path] = seen_paths[target_guest]
                    continue

                if member.isdir():
                    host_path.mkdir(parents=True, exist_ok=True)
                    mode = stat_mod.S_IFDIR | (member.mode & 0o7777)
                    record_stat_and_path(guest_path, mode, member.uid, member.gid, 0)
                elif member.issym():
                    if host_path.is_dir():
                        shutil.rmtree(host_path)
                    host_path.write_bytes(member.linkname.encode("utf-8"))
                    mode = stat_mod.S_IFLNK | 0o777
                    record_stat_and_path(guest_path, mode, member.uid, member.gid, 0)
                elif member.isfile():
                    if host_path.is_dir():
                        shutil.rmtree(host_path)
                    extracted = tf.extractfile(member)
                    data = extracted.read() if extracted is not None else b""
                    host_path.write_bytes(data)
                    mode = stat_mod.S_IFREG | (member.mode & 0o7777)
                    record_stat_and_path(guest_path, mode, member.uid, member.gid, 0)

                if member.mtime > 0 and host_path.exists():
                    os.utime(host_path, (member.mtime, member.mtime))

        if overlay_dir is not None and overlay_dir.is_dir():
            for item in sorted(overlay_dir.rglob("*")):
                rel_posix = item.relative_to(overlay_dir).as_posix()
                guest_path = normalize_guest_path(rel_posix)
                if not guest_path:
                    continue
                ensure_parent_dirs(guest_path)
                host_path = data_dir / guest_path.lstrip("/")
                st = item.lstat()
                if stat_mod.S_ISLNK(st.st_mode):
                    link_target = os.readlink(item)
                    if host_path.is_dir():
                        shutil.rmtree(host_path)
                    host_path.write_bytes(link_target.encode("utf-8"))
                    record_stat_and_path(guest_path, stat_mod.S_IFLNK | 0o777, 0, 0, 0)
                elif item.is_dir():
                    host_path.mkdir(parents=True, exist_ok=True)
                    record_stat_and_path(guest_path, stat_mod.S_IFDIR | (st.st_mode & 0o7777 or 0o755), 0, 0, 0)
                elif item.is_file():
                    if host_path.is_dir():
                        shutil.rmtree(host_path)
                    shutil.copy2(item, host_path)
                    perm = 0o755 if (st.st_mode & 0o111) else (st.st_mode & 0o7777 or 0o644)
                    record_stat_and_path(guest_path, stat_mod.S_IFREG | perm, 0, 0, 0)

        conn.commit()
    except BaseException:
        if conn.in_transaction:
            conn.rollback()
        raise
    finally:
        conn.close()

    (out_dir / ".arch").write_text("aarch64\n", encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tarball", type=Path, help="Input Alpine aarch64 rootfs .tar.gz")
    parser.add_argument("output", type=Path, help="Output fakefs directory (contains data/ and meta.db)")
    parser.add_argument("--overlay", type=Path, default=None, help="Optional overlay tree merged into fakefs")
    args = parser.parse_args()
    build_fakefs(args.tarball.resolve(), args.output.resolve(), args.overlay.resolve() if args.overlay else None)


if __name__ == "__main__":
    main()
