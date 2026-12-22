import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import uuid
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

    @patch('portable.crash.post', return_value=OK)
    def test_no_send_until_allowed_and_immediate_manual_replay(self, post):
        self.assertFalse(self.client.launch())
        self.assertFalse(self.client.enabled)
        self.client.capture(RuntimeError)
        self.client.capture(ValueError, fatal=True)
        self.client.drain(self.client.cancel)
        self.schedule.assert_not_called()
        post.assert_not_called()
        prompt = CrashReporter(self.root, '1.0.1')
        self.assertTrue(prompt.launch())
        self.assertFalse(prompt.launch())
        prompt.set_enabled(False)
        self.assertFalse(prompt.state['events'])
        prompt.capture(None, code=-9)
        installation = StartupReport(self.root).installation()
        body = prompt.state['events'][0]['body']
        self.assertEqual(body['exception']['code'], '-9')
        self.assertEqual(body['level'], 'error')
        self.assertEqual(body['installation_id'], installation)
        restarted = CrashReporter(self.root, '1.0.2')
        self.assertFalse(restarted.launch())
        self.assertFalse(restarted.enabled)
        restarted.drain(restarted.cancel)
        post.assert_not_called()
        self.assertEqual(StartupReport(self.root).installation(), installation)
        restarted.set_enabled(True)
        self.schedule.assert_called_once()
        restarted.drain(restarted.cancel)
        post.assert_called_once()
        self.assertEqual(json.loads(post.call_args.args[0]), body)
        again = CrashReporter(self.root, '1.0.2')
        self.assertFalse(again.launch())
        self.assertTrue(again.enabled)
        self.assertFalse(again.state['events'])

    @patch('portable.crash.time.time', return_value=1800000000)
    def test_thirty_day_cooldown_never_grants_consent_and_restarts_on_each_no(self, clock):
        self.client.launch()
        self.client.set_enabled(False)
        self.client.capture(RuntimeError)
        clock.return_value += 30 * 86400
        expired = CrashReporter(self.root, '1.0.1')
        self.assertFalse(expired.launch())
        self.assertFalse(expired.state['events'])
        expired.capture(ValueError, fatal=True)
        due = CrashReporter(self.root, '1.0.2')
        self.assertTrue(due.launch())
        self.assertFalse(due.enabled)
        due.set_enabled(False)
        clock.return_value += 30 * 86400 - 1
        due.capture(RuntimeError)
        self.assertFalse(CrashReporter(self.root, '1.0.2').launch())
        clock.return_value += 1
        self.assertTrue(CrashReporter(self.root, '1.0.2').launch())
        self.schedule.assert_not_called()

    @patch('portable.crash.post', return_value=OK)
    def test_identity_change_is_not_authorized(self, post):
        self.client.set_enabled(True)
        self.client.capture(RuntimeError)
        self.client.identity.id_path.write_text(str(uuid.uuid4()))
        self.client.drain(self.client.cancel)
        other = CrashReporter(self.root, '1.0.2')
        self.assertFalse(other.launch())
        self.assertFalse(other.enabled)
        self.assertFalse(other.state['events'])
        other.capture(ValueError)
        self.assertTrue(CrashReporter(self.root, '1.0.2').launch())
        post.assert_not_called()

    @patch('portable.crash.post', return_value=OK)
    def test_prior_explicit_permission_requires_matching_installation_and_queue(self, post):
        self.client.launch()
        self.client.capture(RuntimeError)
        queue = json.loads(self.client.file.read_bytes())
        grant = str(uuid.uuid4())
        queue['grant'] = grant
        self.client.file.write_text(json.dumps(queue))
        self.client.permission.unlink()
        (self.client.file.parent / 'crashes.enabled').write_text(grant)
        current = CrashReporter(self.root, '1.0.2')
        self.assertFalse(current.launch())
        self.assertTrue(current.enabled)
        current.drain(current.cancel)
        self.assertEqual(json.loads(post.call_args.args[0]), queue['events'][0]['body'])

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
        self.assertFalse(restarted.state['events'])
        restarted.set_enabled(True)
        self.assertFalse(restarted.state['events'])

    def test_old_queue_is_not_consent(self):
        previous = self.client.identity.installation()
        self.client.file.write_text(json.dumps({'events': [], 'attempts': [], 'retry': 0}))
        self.client.launch()
        self.assertFalse(self.client.enabled)
        self.assertFalse(self.client.state['events'])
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
        self.assertFalse(CrashReporter(self.root, '1.0.2').launch())
        self.assertFalse(current.authorized)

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
        self.assertTrue(accepted(b'{"code":0}'))
        self.assertTrue(accepted(b'{"code":0,"message":"saved"}'))
        for value in [b'{}', b'{"code":0.0}', b'{"code":false,"message":"ok","data":null}', b'bad']:
            self.assertFalse(accepted(value))
