#!/usr/bin/env python3
"""Unit tests for runtime/scripts/fakefsify.py (SQLite transaction & hardlink safety)."""

from __future__ import annotations

import io
import os
from pathlib import Path
import sqlite3
import struct
import sys
import tarfile
import tempfile
import unittest

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import fakefsify  # noqa: E402


def _add_file(tf: tarfile.TarFile, name: str, data: bytes, mode: int = 0o644) -> None:
    info = tarfile.TarInfo(name=name)
    info.size = len(data)
    info.mode = mode
    tf.addfile(info, io.BytesIO(data))


def _add_dir(tf: tarfile.TarFile, name: str, mode: int = 0o755) -> None:
    info = tarfile.TarInfo(name=name)
    info.type = tarfile.DIRTYPE
    info.mode = mode
    tf.addfile(info)


def _add_hardlink(tf: tarfile.TarFile, name: str, linkname: str) -> None:
    info = tarfile.TarInfo(name=name)
    info.type = tarfile.LNKTYPE
    info.linkname = linkname
    tf.addfile(info)


class FakefsifyTests(unittest.TestCase):
    def test_transaction_begins_after_executescript_and_wraps_inserts(self) -> None:
        source = (SCRIPTS_DIR / "fakefsify.py").read_text(encoding="utf-8")
        exec_idx = source.index("cur.executescript(")
        begin_idx = source.index('cur.execute("BEGIN;")')
        self.assertGreater(
            begin_idx,
            exec_idx,
            "BEGIN; must run after cur.executescript() so explicit transaction is not implicitly committed",
        )

        # Spy on sqlite3.connect to assert conn.in_transaction is True during INSERTs
        in_tx_during_inserts: list[bool] = []
        real_connect = sqlite3.connect

        class SpyCursor(sqlite3.Cursor):
            def execute(self, sql, *args, **kwargs):
                if isinstance(sql, str) and sql.lstrip().upper().startswith("INSERT INTO STATS"):
                    in_tx_during_inserts.append(self.connection.in_transaction)
                return super().execute(sql, *args, **kwargs)

        class SpyConnection(sqlite3.Connection):
            def cursor(self, *args, **kwargs):
                return super().cursor(SpyCursor)

        with tempfile.TemporaryDirectory(prefix="gb-fakefs-tx-") as tmp:
            tmp_path = Path(tmp)
            tar_path = tmp_path / "root.tar.gz"
            with tarfile.open(tar_path, "w:gz") as tf:
                _add_file(tf, "etc/hello.txt", b"world\n")

            out_dir = tmp_path / "out"
            orig_connect = fakefsify.sqlite3.connect
            try:
                fakefsify.sqlite3.connect = lambda *a, **kw: real_connect(*a, factory=SpyConnection, **kw)
                fakefsify.build_fakefs(tar_path, out_dir)
            finally:
                fakefsify.sqlite3.connect = orig_connect

            self.assertTrue(in_tx_during_inserts, "expected INSERT INTO stats statements to run")
            self.assertTrue(
                all(in_tx_during_inserts),
                f"expected explicit SQLite transaction active during all INSERTs, got {in_tx_during_inserts}",
            )

    def test_hardlink_missing_source_and_directory_overwrite_are_handled_safely(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gb-fakefs-lnk-") as tmp:
            tmp_path = Path(tmp)
            tar_path = tmp_path / "hardlinks.tar.gz"
            with tarfile.open(tar_path, "w:gz") as tf:
                _add_file(tf, "bin/busybox", b"#!/bin/sh\necho hi\n", mode=0o755)
                # Normal hardlink sharing inode
                _add_hardlink(tf, "bin/ash", "bin/busybox")
                # Directory that will be replaced by a hardlink later (previously raised IsADirectoryError)
                _add_dir(tf, "bin/replaced_dir")
                _add_file(tf, "bin/replaced_dir/nested.txt", b"nested")
                _add_hardlink(tf, "bin/replaced_dir", "bin/busybox")
                # Hardlink whose target does not exist (e.g. skipped /dev node or absent file)
                _add_hardlink(tf, "bin/dangling", "dev/null")
                # Hardlink pointing to a directory (illegal on POSIX)
                _add_dir(tf, "etc/some_dir")
                _add_hardlink(tf, "etc/dir_lnk", "etc/some_dir")
                # Self-referential hardlink must not unlink source
                _add_hardlink(tf, "bin/busybox", "bin/busybox")

            out_dir = tmp_path / "out"
            fakefsify.build_fakefs(tar_path, out_dir)

            busybox_host = out_dir / "data" / "bin" / "busybox"
            ash_host = out_dir / "data" / "bin" / "ash"
            replaced_host = out_dir / "data" / "bin" / "replaced_dir"
            dangling_host = out_dir / "data" / "bin" / "dangling"
            dir_lnk_host = out_dir / "data" / "etc" / "dir_lnk"

            self.assertTrue(busybox_host.is_file())
            self.assertTrue(ash_host.is_file())
            self.assertTrue(replaced_host.is_file())
            self.assertFalse(dangling_host.exists())
            self.assertFalse(dir_lnk_host.exists())

            # Host files share the exact same OS inode
            self.assertEqual(os.stat(busybox_host).st_ino, os.stat(ash_host).st_ino)
            self.assertEqual(os.stat(busybox_host).st_ino, os.stat(replaced_host).st_ino)

            # SQLite meta.db shares the same fakefs inode and preserves user_version=3
            conn = sqlite3.connect(str(out_dir / "meta.db"))
            try:
                self.assertEqual(conn.execute("PRAGMA user_version").fetchone()[0], 3)
                inodes = dict(
                    conn.execute(
                        "SELECT path, inode FROM paths WHERE path IN (?, ?, ?)",
                        (b"/bin/busybox", b"/bin/ash", b"/bin/replaced_dir"),
                    ).fetchall()
                )
                self.assertEqual(len(inodes), 3)
                self.assertEqual(inodes[b"/bin/busybox"], inodes[b"/bin/ash"])
                self.assertEqual(inodes[b"/bin/busybox"], inodes[b"/bin/replaced_dir"])
                stat_blob = conn.execute(
                    "SELECT stat FROM stats WHERE inode = ?",
                    (inodes[b"/bin/busybox"],),
                ).fetchone()[0]
                mode, _, _, _ = struct.unpack("<IIII", stat_blob)
                self.assertEqual(mode & 0o777, 0o755)
            finally:
                conn.close()


if __name__ == "__main__":
    unittest.main()
