"""Synthetic Docker export fixtures for the root filesystem filter."""

import io
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

FILTER = Path(__file__).resolve().parents[1] / "filter-export.py"
PAYLOAD = b"a file with contents\n"
LONG_PATH = "usr/share/" + "nested/" * 18 + "document"


class TestFilterExport(unittest.TestCase):
    def run_filter(self, split):
        stream = io.BytesIO()
        with tarfile.open(fileobj=stream, mode="w", format=tarfile.PAX_FORMAT) as archive:

            def add(name, kind=tarfile.REGTYPE, data=None, **metadata):
                info = tarfile.TarInfo(name)
                info.type = kind
                for key, value in metadata.items():
                    setattr(info, key, value)
                if data is not None:
                    info.size = len(data)
                archive.addfile(info, io.BytesIO(data) if data is not None else None)

            for name in (".dockerenv", "./etc/hostname", "etc/hosts", "etc/resolv.conf"):
                add(name)
            add("etc/.keep", data=PAYLOAD)
            add(
                LONG_PATH,
                data=PAYLOAD,
                uid=123,
                gid=456,
                mode=0o754,
                pax_headers={"SCHILY.xattr.user.fixture": "contents", "mtime": "1767225600.123"},
            )
            add("usr/share/link", tarfile.SYMTYPE, linkname="document")
            add("usr/share/hard", tarfile.LNKTYPE, linkname=LONG_PATH)
            add("dev/fixture", tarfile.CHRTYPE, devmajor=12, devminor=34, mode=0o600)
            add("boot/efi/", tarfile.DIRTYPE, mode=0o700)
            add("./boot/efi/loader/entries/example.conf", data=b"title Example\n")

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp) / "root.tar"
            esp = Path(temp) / "esp.tar"
            command = [sys.executable, "-I", str(FILTER), str(root)]
            if split:
                command.extend(["--esp", str(esp)])
            proc = subprocess.run(command, input=stream.getvalue(), capture_output=True, check=True)
            self.assertEqual(proc.stdout, b"")
            self.assertEqual(
                proc.stderr,
                f"{6 if split else 7} entries kept, 4 dropped, {int(split)} moved to the ESP\n".encode(),
            )
            if split:
                with tarfile.open(esp) as archive:
                    self.assertEqual(archive.getnames(), ["loader/entries/example.conf"])
                    self.assertEqual(
                        archive.extractfile("loader/entries/example.conf").read(),
                        b"title Example\n",
                    )
            else:
                self.assertFalse(esp.exists())

            with tarfile.open(root) as archive:
                names = archive.getnames()
                self.assertEqual(
                    names[:6],
                    [
                        "etc/.keep",
                        LONG_PATH,
                        "usr/share/link",
                        "usr/share/hard",
                        "dev/fixture",
                        "boot/efi",
                    ],
                )
                self.assertEqual(
                    names[6:], [] if split else ["./boot/efi/loader/entries/example.conf"]
                )
                info = archive.getmember(LONG_PATH)
                self.assertEqual((info.uid, info.gid, info.mode), (123, 456, 0o754))
                self.assertEqual(info.pax_headers["SCHILY.xattr.user.fixture"], "contents")
                self.assertEqual(info.pax_headers["mtime"], "1767225600.123")
                self.assertEqual(archive.extractfile(info).read(), PAYLOAD)
                symlink = archive.getmember("usr/share/link")
                self.assertTrue(symlink.issym())
                self.assertEqual(symlink.linkname, "document")
                hardlink = archive.getmember("usr/share/hard")
                self.assertTrue(hardlink.islnk())
                self.assertEqual(hardlink.linkname, LONG_PATH)
                device = archive.getmember("dev/fixture")
                self.assertTrue(device.ischr())
                self.assertEqual((device.devmajor, device.devminor, device.mode), (12, 34, 0o600))

    def test_rootfs_only(self):
        self.run_filter(split=False)

    def test_rootfs_and_esp(self):
        self.run_filter(split=True)
