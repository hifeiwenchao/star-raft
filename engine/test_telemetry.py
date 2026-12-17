from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import uuid

from portable.telemetry import StartupReport


class TelemetryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.client = StartupReport(self.root)

    @patch('portable.telemetry.post')
    def test_identity(self, post):
        post.return_value = (200, None, b'{"code":0}')
        for version in ['1.0.0', '1.1.0']:
            self.assertTrue(StartupReport(self.root).report(version))
        a, b = [json.loads(call.args[0]) for call in post.call_args_list]
        self.assertEqual(set(a), {'app_id', 'event', 'version', 'os', 'installation_id', 'event_id'})
        self.assertEqual((a['app_id'], a['event']), ('star-raft', 'startup'))
        self.assertEqual(a['installation_id'], b['installation_id'])
        self.assertNotEqual(a['event_id'], b['event_id'])
        for field in ('installation_id', 'event_id'):
            self.assertEqual(str(uuid.UUID(a[field], version=4)), a[field])

    @patch('portable.telemetry.post', return_value=(200, None, b'{"code":0}'))
    def test_legacy_installation(self, post):
        value = self.client.installation()
        self.client.id_path.rename(self.client.legacy_id)
        (self.client.directory / 'enabled').write_bytes(b'no')
        self.assertTrue(StartupReport(self.root).report('1.0.0'))
        self.assertEqual(json.loads(post.call_args.args[0])['installation_id'], value)

    def test_concurrent_creation(self):
        with ThreadPoolExecutor(8) as pool:
            ids = list(pool.map(lambda _: StartupReport(self.root).installation(), range(32)))
        self.assertEqual(len(set(ids)), 1)

    @patch('portable.telemetry.post')
    def test_retry_identity_and_limit(self, post):
        post.side_effect = [(429, '60', b''), TimeoutError(), (503, None, b'')]
        with patch.object(self.client.cancel, 'wait', return_value=False) as wait:
            self.assertFalse(self.client.report('1.0.0'))
        self.assertEqual(post.call_count, 3)
        self.assertEqual(len(set(c.args[0] for c in post.call_args_list)), 1)
        self.assertEqual([int(c.args[0]) for c in wait.call_args_list], [60, 30])

    @patch('portable.telemetry.post')
    def test_terminal_responses_and_cancellation(self, post):
        for status in (200, 302, 403, 404, 422, 429):
            post.return_value = (status, '86400', b'{"code":1}')
            self.assertFalse(self.client.report('1.0.0'))
        self.assertEqual(post.call_count, 6)
        post.return_value = (500, None, b'')
        with patch.object(self.client.cancel, 'wait', side_effect=lambda _: self.client.cancel.set()):
            self.assertFalse(self.client.report('1.0.0'))
        self.assertEqual(post.call_count, 7)
