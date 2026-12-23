"""Archive safety checks plus integration checks if the Fedora sources are installed."""
import io
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import patch_tarball as compat


def write_archive(path, sources):
    with tarfile.open(path, "w:xz", preset=0) as tar:
        for (tree, name), data in sources.items():
            entry = tarfile.TarInfo(f"{tree}/{name}")
            entry.mode = 0o755
            entry.size = len(data)
            tar.addfile(entry, io.BytesIO(data))
        link = tarfile.TarInfo("kernel/link")
        link.type = tarfile.SYMTYPE
        link.linkname = "Kbuild"
        tar.addfile(link)


class ArchiveTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.path = Path(work.name) / "test.tar.xz"
        self.backup = self.path.with_name(self.path.name + ".orig")

    def test_conditional_drm_hooks(self):
        for plane, crtc, methods in (
            (compat.OLD_PLANE, compat.OLD_CRTC,
             "    .reset                  = nv_drm_plane_atomic_reset,\n"
             "    .reset                  = nv_drm_atomic_crtc_reset,"),
            (compat.NEW_PLANE, compat.NEW_CRTC,
             "    .atomic_create_state    = nv_drm_plane_atomic_create_state,\n"
             "    .atomic_create_state    = nv_drm_atomic_crtc_create_state,"),
        ):
            result = compat.patch_drm("\n".join((plane, crtc, methods)))
            self.assertEqual(result.count("defined(NV_KMOD_DRM_CREATE)"), 4)
            self.assertEqual(result, compat.patch_drm(result))
            self.assertIn(compat.OLD_CRTC, result)
            self.assertIn(compat.NEW_PLANE, result)

    def test_invalid_archive_untouched(self):
        write_archive(self.path, {("kernel", "Kbuild"): b"partial"})
        before = self.path.read_bytes()
        with self.assertRaisesRegex(ValueError, "missing member"):
            compat.patch_archive(self.path)
        self.assertEqual(self.path.read_bytes(), before)
        self.assertFalse(self.backup.exists())

    def test_atomic_backup_and_repeat(self):
        write_archive(self.path, {("kernel", "Kbuild"): b"old", ("kernel", "other"): b"binary"})
        before = self.path.read_bytes()
        with patch.dict(compat.PATCHES, {"Kbuild": lambda s: s.replace("old", "new")}, clear=True):
            with patch.object(compat.os, "replace", side_effect=OSError("interrupted")):
                with self.assertRaises(OSError):
                    compat.patch_archive(self.path)
            self.assertEqual(self.path.read_bytes(), before)
            compat.patch_archive(self.path)
            inode = self.path.stat().st_ino
            compat.patch_archive(self.path)
            self.assertEqual(self.path.stat().st_ino, inode)
        self.assertEqual(self.backup.read_bytes(), before)
        with tarfile.open(self.path) as tar:
            self.assertEqual(tar.extractfile("kernel/Kbuild").read(), b"new")
            self.assertEqual(tar.getmember("kernel/Kbuild").mode, 0o755)
            self.assertEqual(tar.getmember("kernel/link").linkname, "Kbuild")
            self.assertEqual(tar.extractfile("kernel/other").read(), b"binary")

    def test_installed_sources(self):
        # Copy only the text files to a small test archive, never edit /usr.
        paths = list(Path("/usr/share").glob("nvidia-580xx-kmod-580.196.07/*-x86_64.tar.xz*"))
        if not paths:
            self.skipTest("Fedora 580.196.07 kmodsrc not installed")
        for path in paths:
            if not path.name.endswith((".tar.xz", ".tar.xz.orig")):
                continue
            with self.subTest(path=path):
                write_archive(self.path, compat.read_sources(path))
                compat.patch_archive(self.path)
                sources = compat.read_sources(self.path)
                compat.patch_archive(self.path)
                self.assertEqual(sources, compat.read_sources(self.path))
                for tree in ("kernel", "kernel-open"):
                    self.assertIn(b"nv_kmod_proc_show", sources[tree, "Kbuild"])
                    self.assertIn(b"NV_KMOD_MSR64", sources[tree, "conftest.sh"])
                    proc = sources[tree, "nvidia/nv-procfs.c"]
                    self.assertEqual(proc.count(b"NV_KMOD_SHOW("), 7)
                    self.assertNotIn(b"copy_from_user(", proc)
                    self.assertNotIn(b"= seq_lseek", proc)
                self.assertIn(b"vma_is_mm_backed", sources["kernel-open", "nvidia-uvm/uvm_hmm.c"])


if __name__ == "__main__":
    unittest.main()
