from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import uuid

from portable import crash, telemetry
from portable.telemetry import StartupReport


class TelemetryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.client = StartupReport(self.root)

    @patch('portable.telemetry.http.client.HTTPSConnection')
    def test_direct_api_contract(self, connect):
        response = connect.return_value.getresponse.return_value
        response.status = 200
        response.read.return_value = b'{"code":0,"message":"ok","data":null}'
        for send, path, timeout in ((telemetry.post, 'report', 2), (crash.post, 'crash', 10)):
            self.assertEqual(send(b'{}')[0], 200)
            connect.assert_called_with('api.feiwenchao.com', timeout=timeout)
            method, route, body, headers = connect.return_value.request.call_args.args
            self.assertEqual((method, route, body), ('POST', f'/api/telemetry/v1/{path}', b'{}'))
            self.assertEqual(headers['Content-Type'], 'application/json')
            self.assertFalse({'Authorization', 'Cookie'} & headers.keys())

    @patch('portable.telemetry.post', return_value=(200, None, b'{"code":0}'))
    def test_startup_is_automatic_even_after_upgrade(self, post):
        for flag in (None, b'yes', b'no'):
            if flag:
                self.client.directory.mkdir(exist_ok=True)
                (self.client.directory / 'enabled').write_bytes(flag)
            self.assertTrue(StartupReport(self.root).report('1.0.0'))
            self.assertTrue(self.client.id_path.exists())
        self.assertEqual(post.call_count, 3)
        self.assertFalse((self.client.directory / 'startup.enabled').exists())

    @patch('portable.telemetry.threading.Thread')
    def test_one_background_event_per_process(self, thread):
        self.client.launch('1.0.0')
        self.client.launch('1.0.0')
        thread.assert_called_once_with(target=self.client.report, args=('1.0.0',), daemon=True)
        thread.return_value.start.assert_called_once()

    @patch('portable.telemetry.post')
    def test_unusable_installation_prevents_reporting(self, post):
        self.client.directory.mkdir()
        self.client.id_path.write_bytes(b'invalid')
        self.assertFalse(self.client.report('1.0.0'))
        self.assertEqual(self.client.id_path.read_bytes(), b'invalid')
        with patch.object(self.client, 'installation', side_effect=OSError):
            self.assertFalse(self.client.report('1.0.0'))
        post.assert_not_called()

    @patch('portable.telemetry.post')
    def test_identity(self, post):
        post.return_value = (200, None, b'{"code":0}')
        for version in ['1.0.0', '1.1.0']:
            self.assertTrue(StartupReport(self.root).report(version))
        a, b = [json.loads(call.args[0]) for call in post.call_args_list]
        self.assertEqual(set(a), {'app_id', 'event', 'version', 'os', 'installation_id', 'event_id', 'timestamp'})
        self.assertIs(type(a['timestamp']), int)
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

    @patch('portable.telemetry.post')
    def test_crash_decisions_do_not_affect_startup_or_backoff(self, post):
        crashes = crash.CrashReporter(self.root, '1.2.3')
        crashes.set_enabled(False)
        post.side_effect = [(429, 'invalid', b''), (503, 'NaN', b''), (200, None, b'{"code":0}')]
        with patch.object(self.client.cancel, 'wait', return_value=False) as wait:
            self.assertTrue(self.client.report('1.2.3'))
        self.assertEqual([int(c.args[0]) for c in wait.call_args_list], [5, 30])
        self.assertEqual(self.client.installation(), crashes.identity.installation())
        self.assertFalse(crashes.enabled)
