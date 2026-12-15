import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from scripts.release_manifest import prepare


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.destination = self.root / 'publish'
        (self.root / 'VERSION').write_text('1.10.0\n')
        (self.root / 'RELEASE_NOTES.md').write_text('- 新版\n\n- Update\n', encoding='utf-8')
        for name in ('macos-arm64.dmg', 'macos-x64.dmg', 'windows-x64.zip', 'linux-x64.tar.gz'):
            (self.root / f'StarRaft-{name}').write_bytes(name.encode())

    def test_manifest_maps_each_download_to_its_bytes(self):
        prepare(self.root, 'v1.10.0', self.root, self.destination)
        manifest = json.loads((self.destination / 'latest.json').read_bytes())
        self.assertEqual(manifest['releaseNotes'], ['新版', 'Update'])
        self.assertEqual(manifest['version'], '1.10.0')
        self.assertEqual(set(manifest['platforms']), {'macos-arm64', 'macos-x64', 'windows-x64', 'linux-x64'})
        for key, asset in manifest['platforms'].items():
            name = asset['file']
            content = (self.destination / name).read_bytes()
            self.assertTrue(name.startswith(f'StarRaft-1.10.0-{key}.'))
            self.assertEqual(name, 'StarRaft-1.10.0-' + content.decode())
            self.assertEqual(asset['size'], len(content))
            self.assertEqual(asset['sha256'], hashlib.sha256(content).hexdigest())
            self.assertIn(f"{asset['sha256']}  {name}\n", (self.destination / 'checksums.txt').read_text())

    def test_mismatched_tag_or_incomplete_package_set_blocks_release(self):
        with self.assertRaises(ValueError):
            prepare(self.root, 'v1.1.0', self.root, self.destination)
        (self.root / 'StarRaft-windows-x64.zip').unlink()
        with self.assertRaises(FileNotFoundError):
            prepare(self.root, 'v1.10.0', self.root, self.destination)
        self.assertFalse(self.destination.exists())
