import json
from pathlib import Path
import unittest
from portable import session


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
