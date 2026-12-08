"""Synthetic Docker export fixtures for the root filesystem filter."""

import io
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

FILTER = str(Path(sys.argv.pop(1)).resolve())
PAYLOAD = b"a file with contents\n"
LONG_PATH = "usr/share/" + "nested/" * 18 + "document"
LONG_ESP_PATH = "loader/" + "nested/" * 18 + "entry.conf"
ESP_PAYLOAD = b"title Example\n"
BINARY_XATTR = "\udc80\x00test"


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
            add(
                "./boot/efi/" + LONG_ESP_PATH,
                data=ESP_PAYLOAD,
                pax_headers={"SCHILY.xattr.user.fixture": BINARY_XATTR, "VENDOR.fixture": "opaque"},
            )
            add(
                "boot/efi/loader/alias.conf",
                tarfile.LNKTYPE,
                linkname="./boot/efi/" + LONG_ESP_PATH,
            )
            add("usr/share/résumé.txt", data=PAYLOAD)

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp) / "root.tar"
            esp = Path(temp) / "esp.tar"
            command = [FILTER, str(root)]
            if split:
                command.extend(["--esp", str(esp)])
            proc = subprocess.run(command, input=stream.getvalue(), capture_output=True, check=True)
            self.assertEqual(proc.stdout, b"")
            self.assertEqual(
                proc.stderr,
                f"{7 if split else 9} entries kept, 4 dropped, {2 if split else 0} moved to the ESP\n".encode(),
            )
            if split:
                with tarfile.open(esp) as archive:
                    self.assertEqual(archive.getnames(), [LONG_ESP_PATH, "loader/alias.conf"])
                    self.assertEqual(archive.getmember("loader/alias.conf").linkname, LONG_ESP_PATH)
                    self.assertEqual(archive.extractfile("loader/alias.conf").read(), ESP_PAYLOAD)
                    attrs = archive.getmember(LONG_ESP_PATH).pax_headers
                    self.assertEqual(attrs["SCHILY.xattr.user.fixture"], BINARY_XATTR)
                    self.assertEqual(attrs["VENDOR.fixture"], "opaque")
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
                    names[6:],
                    ["usr/share/résumé.txt"]
                    if split
                    else [
                        "./boot/efi/" + LONG_ESP_PATH,
                        "boot/efi/loader/alias.conf",
                        "usr/share/résumé.txt",
                    ],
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

    def test_truncated_data_leaves_previous_outputs_intact(self):
        ram = io.BytesIO()
        with tarfile.open(fileobj=ram, mode="w", format=tarfile.PAX_FORMAT) as archive:
            large = tarfile.TarInfo("etc/large")
            large.size = 4096
            archive.addfile(large, io.BytesIO(b"x" * large.size))

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp) / "root.tar"
            esp = Path(temp) / "esp.tar"
            root.write_bytes(b"old root")
            esp.write_bytes(b"old esp")
            proc = subprocess.run(
                [FILTER, str(root), "--esp", str(esp)],
                input=ram.getvalue()[:1024],
                capture_output=True,
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn(b"truncated", proc.stderr)
            self.assertEqual(root.read_bytes(), b"old root")
            self.assertEqual(esp.read_bytes(), b"old esp")
            self.assertEqual(sorted(p.name for p in Path(temp).iterdir()), ["esp.tar", "root.tar"])

    def test_gnu_long_names_can_be_split_without_rewriting_root_records(self):
        stream = io.BytesIO()
        with tarfile.open(fileobj=stream, mode="w", format=tarfile.GNU_FORMAT) as archive:
            root_record = tarfile.TarInfo(LONG_PATH)
            root_record.size = len(PAYLOAD)
            archive.addfile(root_record, io.BytesIO(PAYLOAD))
            esp_record = tarfile.TarInfo("boot/efi/" + LONG_ESP_PATH)
            esp_record.size = len(ESP_PAYLOAD)
            archive.addfile(esp_record, io.BytesIO(ESP_PAYLOAD))

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp) / "root.tar"
            esp = Path(temp) / "esp.tar"
            subprocess.run(
                [FILTER, str(root), "--esp", str(esp)],
                input=stream.getvalue(),
                capture_output=True,
                check=True,
            )
            self.assertEqual(root.read_bytes()[:2048], stream.getvalue()[:2048])
            with tarfile.open(esp) as archive:
                self.assertEqual(archive.getnames(), [LONG_ESP_PATH])
                self.assertEqual(archive.extractfile(LONG_ESP_PATH).read(), ESP_PAYLOAD)

    def test_rejects_links_crossing_the_archive_boundary(self):
        stream = io.BytesIO()
        with tarfile.open(fileobj=stream, mode="w") as archive:
            link = tarfile.TarInfo("usr/share/link")
            link.type = tarfile.LNKTYPE
            link.linkname = "boot/efi/loader/config"
            archive.addfile(link)

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp) / "root.tar"
            esp = Path(temp) / "esp.tar"
            proc = subprocess.run(
                [FILTER, str(root), "--esp", str(esp)], input=stream.getvalue(), capture_output=True
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn(b"hard link crosses rootfs and ESP", proc.stderr)
            self.assertFalse(root.exists())
            self.assertFalse(esp.exists())


if __name__ == "__main__":
    unittest.main()
