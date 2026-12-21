import hashlib
import io
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

from portable import updates


class UpdateTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.content = b'download' * 64000
        self.asset = {'size': len(self.content), 'sha256': hashlib.sha256(self.content).hexdigest()}
        self.manifest = {'version': '1.10.0', 'releaseNotes': ['新功能'], 'releaseDate': '2026-12-15',
                         'platforms': {key: dict(self.asset, file=f'StarRaft-1.10.0-{key}.{suffix}')
                                       for key, suffix in [('windows-x64', 'zip'), ('linux-x64', 'tar.gz')]}}

    def check(self, installed='1.9.0', platform='windows-x64'):
        with patch.object(updates, 'fetch', return_value=io.BytesIO(json.dumps(self.manifest).encode())), \
             patch.object(updates, 'platform_key', return_value=platform):
            return updates.check('https://example.test/path/latest.json', installed)

    def test_select_stable_for_correct_os(self):
        self.assertTrue(self.check().url.endswith('/path/StarRaft-1.10.0-windows-x64.zip'))
        self.assertTrue(self.check(platform='linux-x64').url.endswith('linux-x64.tar.gz'))
        self.assertIsNone(self.check('1.10.0'))
        self.assertIsNone(self.check('2.0.0'))
        self.manifest['version'] = '1.11.0-beta'
        with self.assertRaises(ValueError):
            self.check()

    def test_download_stays_on_offered_version_when_latest_changes(self):
        for key in self.manifest['platforms']:
            with self.subTest(platform=key), patch.object(updates, 'platform_key', return_value=key):
                with patch.object(updates, 'fetch', return_value=io.BytesIO(json.dumps(self.manifest).encode())):
                    offer = updates.check(updates.DEFAULT_SOURCE, '1.9.0')
                expected = 'https://github.com/hifeiwenchao/star-raft/releases/download/v1.10.0/' + offer.filename
                with patch.object(updates, 'fetch', return_value=io.BytesIO(self.content)) as fetch:
                    result = updates.download(offer, self.folder, lambda _: None, threading.Event())
                    fetch.assert_called_once_with(expected)
                    self.assertEqual(result.read_bytes(), self.content)

    def test_invalid_sources_or_asset(self):
        for url in ('http://local', 'https://name:pass@site/test', 'file:///tmp/update', 'https://site/'):
            with self.assertRaises(ValueError):
                updates.https_url(url)
        with self.assertRaises(ValueError):
            updates.SecureRedirect().redirect_request(None, None, 302, '', {}, 'http://example.test/data')
        self.manifest['platforms']['windows-x64']['file'] = '../other.exe'
        with self.assertRaises(ValueError):
            self.check()

    def test_save_only_after_verification(self):
        release = self.check()
        target = self.folder / release.filename
        target.write_bytes(b'previous')
        cancel = threading.Event()
        for bad in (self.content[1:], self.content + b'X', self.content[:-1] + b'X'):
            with patch.object(updates, 'fetch', return_value=io.BytesIO(bad)), self.assertRaises(ValueError):
                updates.download(release, self.folder, lambda _: None, cancel)
            self.assertEqual(target.read_bytes(), b'previous')
            self.assertEqual(list(self.folder.iterdir()), [target])
        with patch.object(updates, 'fetch', return_value=io.BytesIO(self.content)):
            self.assertIsNone(updates.download(release, self.folder, lambda _: cancel.set(), cancel))
        self.assertEqual(target.read_bytes(), b'previous')
        cancel.clear()
        progress = []
        with patch.object(updates, 'fetch', return_value=io.BytesIO(self.content)):
            result = updates.download(release, self.folder, progress.append, cancel)
        self.assertEqual(result.read_bytes(), self.content)
        self.assertEqual(progress[-1], len(self.content))

    def test_legacy_source_is_ignored_without_resetting_preferences(self):
        path = self.folder / 'updates.json'
        path.write_text(json.dumps(dict(source='https://example.test/latest.json', automatic=False,
                                        skipped='1.2.0', checked=123)), encoding='utf-8')
        prefs = updates.Preferences.load(path)
        self.assertEqual(prefs, updates.Preferences(automatic=False, skipped='1.2.0', checked=123))
        prefs.save(path)
        self.assertNotIn('source', json.loads(path.read_text(encoding='utf-8')))

    def test_persist_skip_and_check_period(self):
        path = self.folder / 'settings.json'
        prefs = updates.Preferences(skipped='1.1.0', checked=100)
        prefs.save(path)
        self.assertEqual(updates.Preferences.load(path), prefs)
        with patch('time.time', return_value=1000):
            self.assertEqual(prefs.delay(), updates.DAY - 900)
        with patch('time.time', return_value=100 + updates.DAY):
            self.assertEqual(prefs.delay(), 0)
