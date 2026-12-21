import json
from pathlib import Path
import unittest
from portable import session
from portable.capture_model import CaptureModel, memory_size


class SessionTests(unittest.TestCase):
    def setUp(self):
        self.document = (Path(__file__).resolve().parents[1] / 'Tests/Fixtures/session.json').read_bytes()

    def test_encrypted_roundtrip(self):
        model = session.decode(self.document)
        self.assertEqual(model.flows['demo']['webSocket']['state'], 'closed')
        self.assertIn('demo', model.favorites)
        password = '测试-Interop-1'
        sealed = session.encode(model, password)
        self.assertEqual(session.decode(sealed, password).messages['demo'][0][0]['mqtt'][0]['topic'], 'sample')
        with self.assertRaises(ValueError):
            session.decode(sealed, 'other')
        with self.assertRaises(ValueError):
            session.decode(sealed[:-2], password)

    def test_invalid_and_duplicate_rows(self):
        obj = json.loads(self.document)
        obj['flows'] *= 2
        with self.assertRaises(ValueError):
            session.decode(json.dumps(obj).encode())
        with self.assertRaises(ValueError):
            session.decode(b'{}')

    def test_nul_in_payload_round_trips_but_message_id_remains_validated(self):
        model = session.decode(self.document)
        msg = model.messages['demo'][0][0]
        msg.update(kind='text', text='a\0b')
        msg['mqtt'][0]['payloadText'] = 'c\0d'
        for password in (None, 'local-session'):
            with self.subTest(encrypted=bool(password)):
                data = session.encode(model, password)
                restored = session.decode(data, password)
                self.assertEqual(restored.messages['demo'][0][0], msg)
        bad = json.loads(self.document)
        bad['flows'][0]['socketMessages'][0]['id'] = 'a\0b'
        with self.assertRaises(ValueError):
            session.decode(json.dumps(bad).encode())

    def test_dense_mqtt_packets_use_document_bytes_not_python_object_sizes(self):
        doc = json.loads(self.document)
        row = doc['flows'][0]
        packet = dict(packetType='PUBLISH', topic='t', qos=0, payloadText='x')
        template = dict(row['socketMessages'][0], byteCount=240, base64='MAQAAXR4' * 40, mqtt=[packet] * 40)
        row['socketMessages'] = [dict(template, id=str(i)) for i in range(2000)]
        restored = session.decode(json.dumps(doc).encode())
        self.assertEqual(restored.dropped, 0)
        self.assertEqual(len(restored.messages['demo']), 2000)
        self.assertEqual(restored.messages['demo'][-1][0]['mqtt'], [packet] * 40)
        self.assertGreater(restored.bytes, 32 << 20)
        self.assertLessEqual(restored.bytes, restored.budget)
        self.assertEqual(len(session.decode(session.encode(restored)).messages['demo']), 2000)

    def test_import_does_not_raise_limits_for_new_connections(self):
        model = session.decode(self.document)
        model.apply(dict(type='request', flow=dict(model.flows['demo'], id='new')), 1024)
        payload = 'a' * (128 << 10)
        for index in range(132):
            msg = dict(id=str(index), timestamp=1234, fromClient=True, kind='text', text=payload,
                       truncated=False, byteCount=len(payload))
            model.apply(dict(type='webSocketMessage', flowID='new', socketMessage=msg), memory_size(msg))
        self.assertEqual(len(model.messages['new']), 63)
        self.assertEqual(model.drops['new'], 69)
        self.assertEqual(len(session.decode(session.encode(model)).messages['new']), 63)

    def test_custom_limits_do_not_trim_loaded_messages_or_leak_into_new_flows(self):
        doc = json.loads(self.document)
        row = doc['flows'][0]
        row['socketMessages'] = [dict(row['socketMessages'][0], id=str(i)) for i in range(60)]
        limits = CaptureModel(max_flows=100, budget=4 << 20, max_messages=50, per_flow=1 << 20)
        restored = session.decode(json.dumps(doc).encode(), limits=limits)
        self.assertEqual(len(restored.messages['demo']), 60)
        self.assertEqual(restored.max_messages, 50)
        self.assertEqual(restored.per_flow, 1 << 20)
        self.assertEqual(restored.budget, 4 << 20)

    def test_legacy_oversized_connection_remains_readable_but_cannot_be_saved_as_compatible(self):
        doc = json.loads(self.document)
        row = doc['flows'][0]
        payload = 'a' * (128 << 10)
        row['socketMessages'] = [dict(id=str(i), timestamp=1234, fromClient=True, kind='text', text=payload,
                                     truncated=False, byteCount=len(payload)) for i in range(129)]
        restored = session.decode(json.dumps(doc).encode())
        self.assertEqual(len(restored.messages['demo']), 129)
        with self.assertRaisesRegex(ValueError, '16 MiB'):
            session.encode(restored)
