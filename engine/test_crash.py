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

    def test_consent_and_revoke(self):
        self.client.capture(ValueError)
        self.assertFalse(self.client.file.exists())
        self.client.set_enabled(True)
        self.client.capture(None, code=-9)
        body = self.client.state['events'][0]['body']
        self.assertEqual(body['exception']['code'], '-9')
        self.assertEqual(body['level'], 'error')
        self.assertEqual(body['installation_id'], StartupReport(self.root).installation())
        self.client.set_enabled(False)
        self.assertFalse(self.client.file.exists())
        self.assertFalse(self.client.state['events'])

    @patch('portable.crash.post', return_value=OK)
    def test_real_fatal_and_relaunch(self, post):
        program = '''
from pathlib import Path
import sys
from portable.crash import CrashReporter
class UI:
    report_callback_exception = None
client = CrashReporter(Path(sys.argv[1]), '1.0.0')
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
