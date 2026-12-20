import hashlib
from pathlib import Path
import tarfile
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import zipfile

from scripts import verify_release_draft as draft


class DraftTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.source = self.root / "draft"
        (self.root / "VERSION").write_bytes(b"1.2.3\n")
        (self.root / "RELEASE_NOTES.md").write_text("- Test")
        (self.root / "engine").mkdir()
        (self.root / "engine/capture_addon.py").write_bytes(b"sample\n")
        for arch in ("arm64", "x64"):
            (self.root / f"StarRaft-macos-{arch}.dmg").write_bytes(arch.encode())
        root_patch = patch.object(draft, "ROOT", self.root)
        root_patch.start()
        self.addCleanup(root_patch.stop)

    def prepare(self, windows=b"1.2.3\r\n", linux=b"1.2.3\n"):
        with zipfile.ZipFile(self.root / "StarRaft-windows-x64.zip", "w") as archive:
            archive.writestr("StarRaft/StarRaft.exe", b"app")
            archive.writestr("StarRaft/_internal/engine/mitmdump.exe", b"proxy")
            archive.writestr("StarRaft/_internal/VERSION", windows)
            archive.writestr("StarRaft/_internal/engine/capture_addon.py", b"sample\r\n")
        app = self.root / "StarRaft"
        (app / "_internal/engine").mkdir(parents=True)
        for name in ("StarRaft", "_internal/engine/mitmdump"):
            (app / name).write_bytes(b"executable")
            (app / name).chmod(0o755)
        (app / "_internal/VERSION").write_bytes(linux)
        (app / "_internal/engine/capture_addon.py").write_bytes(b"sample\n")
        with tarfile.open(self.root / "StarRaft-linux-x64.tar.gz", "w:gz") as archive:
            archive.add(app, arcname="StarRaft")
        draft.prepare(self.root, "v1.2.3", self.root, self.source)
        return hashlib.sha256((self.source / "latest.json").read_bytes()).hexdigest()

    @patch.object(draft.subprocess, "run")
    def test_both_macs_must_be_checked(self, run):
        draft.verify(self.source, "v1.2.3", self.prepare())
        self.assertEqual([call.args[0][2] for call in run.call_args_list], ["arm64", "x86_64"])
        self.assertTrue(all(call.kwargs["check"] for call in run.call_args_list))

    def test_wrong_digest_tag_extra_file_or_changed_archive(self):
        digest = self.prepare()
        with self.assertRaisesRegex(ValueError, "digest"):
            draft.verify(self.source, "v1.2.3", "0" * 64)
        with self.assertRaisesRegex(ValueError, "Tag"):
            draft.verify(self.source, "v1.2.4", digest)
        extra = self.source / "extra"
        extra.touch()
        with self.assertRaisesRegex(ValueError, "Unexpected files"):
            draft.verify(self.source, "v1.2.3", digest)
        extra.unlink()
        next(self.source.glob("*.dmg")).write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "Checksums"):
            draft.verify(self.source, "v1.2.3", digest)

    def test_wrong_windows_version_even_with_matching_digest(self):
        with self.assertRaisesRegex(ValueError, "Windows version"):
            draft.verify(self.source, "v1.2.3", self.prepare(windows=b"1.2.2"))

    def test_wrong_linux_version_even_with_matching_digest(self):
        with self.assertRaisesRegex(ValueError, "Linux"):
            draft.verify(self.source, "v1.2.3", self.prepare(linux=b"1.2.2"))
