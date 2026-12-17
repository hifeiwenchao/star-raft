import tempfile
import unittest
from pathlib import Path
from portable.capture_model import CaptureModel
from portable.live import Traffic, Journal


class LiveTests(unittest.TestCase):
    def test_queue_and_topic(self):
        with tempfile.TemporaryDirectory() as folder:
            journal = Journal(Path(folder))
            journal.start('a/+')
            journal.add('a', {'mqtt': [{'topic': 'ignored'}]})
            for i in range(105):
                journal.add('a', {'id': i, 'mqtt': [{'topic': 'a/b'}]})
            journal.stop()
            self.assertFalse(journal.error)
            file, = journal.files()
            with file.open('ab') as output:
                output.write(b'{')
            first, offset = journal.page(file, 0)
            second, end = journal.page(file, offset)
            self.assertIsNone(end)
            self.assertEqual([r['message']['id'] for r in first+second], list(range(105)))

    def test_quota(self):
        with tempfile.TemporaryDirectory() as folder:
            journal = Journal(Path(folder), limit=128, quota=256)
            journal.start('')
            for i in range(20):
                journal.add('a', {'id': i, 'text': 'x'*40})
            journal.stop()
            self.assertFalse(journal.error)
            self.assertLessEqual(sum(p.stat().st_size for p in journal.files()), 256)
            self.assertIn(19, [journal.page(f, 0)[0][0]['message']['id'] for f in journal.files()])

    def test_rates(self):
        traffic = Traffic()
        for i in range(100):
            traffic.add(i, i)
        traffic.add(2, 99)
        self.assertEqual(len(traffic.buckets), 60)
        self.assertEqual(traffic.peak_bytes, 101)
        self.assertTrue(traffic.label(100).startswith('2 条/s'))
        self.assertTrue(traffic.label(101).startswith('0 条/s'))

    def test_pin_retained_after_update(self):
        model = CaptureModel(max_flows=2)
        model.apply(dict(type='request', flow=dict(id='one', annotation=dict(isPinned=True, color='blue'))), 1)
        model.apply(dict(type='update', flow=dict(id='one')), 1)
        for key in ['two', 'three']:
            model.apply(dict(type='request', flow=dict(id=key)), 1)
        self.assertEqual(list(model.flows), ['one', 'three'])
        self.assertEqual(model.flows['one']['annotation']['color'], 'blue')
