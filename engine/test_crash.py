import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from portable.crash import CrashReporter, accepted
from portable.telemetry import StartupReport

OK = (200, None, b'{"code":0,"message":"ok","data":null}')


class CrashTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.client = CrashReporter(self.root, '1.0.0')
        self.schedule = patch.object(CrashReporter, 'schedule').start()
        self.addCleanup(patch.stopall)

    def test_explicit_reporting_and_persistent_opt_out(self):
        self.client.launch()
        self.assertFalse(self.client.enabled)
        self.client.capture(RuntimeError)
        self.assertFalse(self.client.identity.directory.exists())
        self.client.set_enabled(True)
        installation = StartupReport(self.root).installation()
        self.assertTrue(self.client.enabled)
        self.assertFalse(self.client.state['events'])
        self.client.capture(None, code=-9)
        body = self.client.state['events'][0]['body']
        self.assertEqual(body['exception']['code'], '-9')
        self.assertEqual(body['level'], 'error')
        self.assertEqual(body['installation_id'], installation)
        self.client.set_enabled(False)
        self.assertFalse(self.client.file.exists())
        self.assertFalse(self.client.state['events'])

        restarted = CrashReporter(self.root, '1.0.1')
        restarted.launch()
        self.assertFalse(restarted.enabled)
        restarted.capture(RuntimeError)
        self.assertFalse(restarted.file.exists())
        self.assertEqual(StartupReport(self.root).installation(), installation)
        restarted.set_enabled(True)
        again = CrashReporter(self.root, '1.0.2')
        again.launch()
        self.assertTrue(again.enabled)
        self.assertFalse(again.state['events'])

    def test_opt_out_clears_queue_left_by_interrupted_shutdown(self):
        self.client.launch()
        self.client.set_enabled(True)
        self.client.capture(RuntimeError, fatal=True)
        queued = self.client.file.read_bytes()
        self.client.set_enabled(False)
        # Simulate quitting after saving the preference but before removing the outbox.
        self.client.file.write_bytes(queued)
        restarted = CrashReporter(self.root, '1.0.2')
        restarted.launch()
        self.assertFalse(restarted.enabled)
        self.assertFalse(restarted.file.exists())
        restarted.set_enabled(True)
        self.assertFalse(restarted.state['events'])

    def test_old_queue_is_not_consent(self):
        previous = self.client.identity.installation()
        self.client.file.write_text(json.dumps({'events': [], 'attempts': [], 'retry': 0}))
        self.client.launch()
        self.assertFalse(self.client.enabled)
        self.assertFalse(self.client.file.exists())
        self.client.set_enabled(True)
        self.assertEqual(previous, self.client.identity.installation())
        self.assertFalse(self.client.state['events'])

    @patch('portable.crash.post', return_value=OK)
    def test_only_matching_consent_and_known_fields_can_be_replayed(self, post):
        self.client.set_enabled(True)
        self.client.capture(RuntimeError, fatal=True)
        legacy = self.client.file.read_bytes()
        self.client.set_enabled(False)
        self.client.set_enabled(True)
        self.client.file.write_bytes(legacy)
        current = CrashReporter(self.root, '1.0.1')
        current.launch()
        self.assertTrue(current.enabled)
        current.drain(current.cancel)
        post.assert_not_called()

        for _ in range(4):
            current.capture(RuntimeError, fatal=True)
        queue = json.loads(current.file.read_bytes())
        entries = queue['events']
        entries[0]['body']['context']['raw'] = 'private-value'
        entries[1]['body']['exception']['message'] = 'private-value'
        entries[2]['body']['exception']['stack_trace'] = '/home/private-value'
        current.file.write_text(json.dumps(queue))
        restarted = CrashReporter(self.root, '1.0.2')
        restarted.launch()
        restarted.drain(restarted.cancel)
        post.assert_called_once()
        self.assertNotIn(b'private-value', post.call_args.args[0])
        self.assertEqual(json.loads(post.call_args.args[0]), entries[3]['body'])
        self.assertNotIn(b'private-value', restarted.file.read_bytes())

    @patch('portable.crash.post', return_value=OK)
    def test_real_fatal_and_relaunch(self, post):
        program = '''
from pathlib import Path
import sys
from portable.crash import CrashReporter
class UI:
    report_callback_exception = None
client = CrashReporter(Path(sys.argv[1]), '1.0.0')
client.launch()
client.set_enabled(True)
client.install(UI())
raise ValueError('Cookie: private-value https://example.test')
'''
        process = subprocess.run([sys.executable, '-c', program, str(self.root)], capture_output=True, timeout=10)
        self.assertNotEqual(process.returncode, 0)
        client = CrashReporter(self.root, '1.1.0')
        client.launch()
        client.drain(client.cancel)
        body = json.loads(post.call_args.args[0])
        self.assertNotIn('private-value', str(body))
        self.assertNotIn('example.test', str(body))
        self.assertNotIn('event', body)
        self.assertEqual(body['version'], '1.0.0')
        self.assertEqual(body['level'], 'fatal')
        self.assertEqual(body['exception']['type'], 'ValueError')
        self.assertIn('__main__:', body['exception']['stack_trace'])
        self.assertFalse(client.state['events'])

    def test_corrupt_queue_preserves_independent_permission(self):
        self.client.set_enabled(True)
        for raw in (b'not valid JSON', b'[]', b'null'):
            self.client.file.write_bytes(raw)
            current = CrashReporter(self.root, '1.0.1')
            current.launch()
            self.assertTrue(current.enabled)
            self.assertFalse(current.state['events'])
        current.set_enabled(False)
        self.assertFalse(self.client.permission.exists())

    @patch('portable.crash.post', side_effect=[(429, '120', b''), TimeoutError(), (503, None, b''), OK])
    def test_retry(self, post):
        self.client.set_enabled(True)
        self.client.capture(RuntimeError)
        with patch('portable.crash.time.time', return_value=1800000000) as clock:
            clock.return_value = self.client.state['events'][0]['body']['timestamp']
            def advance(wait):
                clock.return_value += wait
            with patch.object(self.client.cancel, 'wait', side_effect=advance) as wait:
                self.client.drain(self.client.cancel)
                self.assertGreaterEqual(wait.call_args_list[0].args[0], 120)
        self.assertEqual(post.call_count, 4)
        self.assertEqual(len({c.args[0] for c in post.call_args_list}), 1)

    @patch('portable.crash.post', return_value=(413, None, b'<html>'))
    def test_limits_and_terminal(self, post):
        self.client.set_enabled(True)
        for _ in range(25):
            self.client.capture(ValueError, fatal=True)
        self.assertEqual(len(self.client.state['events']), 20)
        self.client = CrashReporter(self.root, '1.0.1')
        self.client.launch()
        self.client.drain(self.client.cancel)
        self.assertEqual(post.call_count, 5)
        self.client.launch()
        self.client.drain(self.client.cancel)
        self.assertEqual(post.call_count, 5)
        self.assertEqual(sum(e['rejected'] for e in self.client.state['events']), 5)
        self.client.prune(self.client.state['events'][-1]['body']['timestamp']+604801)
        self.assertFalse(self.client.state['events'])

    def test_ack(self):
        self.assertTrue(accepted(OK[2]))
        for value in [b'{}', b'{"code":0}', b'{"code":false,"message":"ok","data":null}', b'bad']:
            self.assertFalse(accepted(value))
