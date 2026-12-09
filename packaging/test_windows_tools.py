import json
from pathlib import Path
import tempfile
import tarfile
import unittest

from fetch_windows_tools import (
    MANIFEST,
    SWAP_JOURNAL,
    apply_rules,
    glob_regex,
    recover_swap,
    safe_member,
    validate_tar_members,
)


class WindowsToolsTest(unittest.TestCase):
    def test_archive_paths_reject_traversal_and_platform_ambiguity(self):
        for value in ("../x", "/x", r"..\x", r"C:\x", "C:x", "x\x00y", ""):
            self.assertFalse(safe_member(value), value)
        for value in ("bin/tool.exe", "data/file..name", "./tool.exe"):
            self.assertTrue(safe_member(value), value)

    def test_glob_star_does_not_cross_directory_boundaries(self):
        self.assertIsNotNone(glob_regex("*/Library/bin/*.exe").fullmatch(
            "poppler-26.09.0/Library/bin/pdftotext.exe"
        ))
        self.assertIsNone(glob_regex("*.dll").fullmatch("nested/tool.dll"))

    def test_lock_is_https_pinned_and_has_unique_ids(self):
        lock_path = Path(__file__).with_name("windows_tools.lock.json")
        lock = json.loads(lock_path.read_text(encoding="utf-8"))
        self.assertEqual(lock["schema"], 1)
        ids = [artifact["id"] for artifact in lock["artifacts"]]
        self.assertEqual(len(ids), len(set(ids)))
        for artifact in lock["artifacts"]:
            self.assertTrue(artifact["url"].startswith("https://"))
            self.assertRegex(artifact["sha256"], r"^[0-9a-f]{64}$")
            self.assertTrue(artifact["rules"])

    def test_tar_links_are_rejected_before_extraction(self):
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary) / "links.tar"
            with tarfile.open(archive, "w") as handle:
                link = tarfile.TarInfo("escape")
                link.type = tarfile.SYMTYPE
                link.linkname = "../outside"
                handle.addfile(link)
            with self.assertRaisesRegex(RuntimeError, "links and special files"):
                validate_tar_members(archive)

    def test_interrupted_output_swap_restores_managed_backup(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            output = root / "tools"
            backup = root / "tools.old"
            staging = root / "tools.new"
            backup.mkdir()
            (backup / MANIFEST).write_text("{}", encoding="utf-8")
            staging.mkdir()
            (root / SWAP_JOURNAL).write_text(
                json.dumps({
                    "output": str(output),
                    "backup": str(backup),
                    "staging": str(staging),
                }),
                encoding="utf-8",
            )
            recover_swap(output)
            self.assertTrue((output / MANIFEST).is_file())
            self.assertFalse(backup.exists())
            self.assertFalse(staging.exists())
            self.assertFalse((root / SWAP_JOURNAL).exists())

    def test_rules_copy_exact_glob_and_tree_outputs(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            extracted = root / "extract"
            output = root / "output"
            (extracted / "bin").mkdir(parents=True)
            (extracted / "share/tool").mkdir(parents=True)
            (extracted / "bin/tool.exe").write_bytes(b"exe")
            (extracted / "share/tool/data.txt").write_bytes(b"data")
            artifact = {
                "id": "fixture",
                "rules": [
                    {"type": "exact", "from": "bin/tool.exe", "to": "bin/tool.exe"},
                    {"type": "tree", "from": "share/tool", "to": "share/tool"},
                ],
            }
            written = apply_rules(artifact, extracted, output)
            self.assertEqual(set(written), {"bin/tool.exe", "share/tool/data.txt"})
            self.assertEqual((output / "bin/tool.exe").read_bytes(), b"exe")
            self.assertEqual((output / "share/tool/data.txt").read_bytes(), b"data")


if __name__ == "__main__":
    unittest.main()
