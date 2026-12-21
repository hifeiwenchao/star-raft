import unittest
from portable.capture_model import CaptureModel


class RetentionTests(unittest.TestCase):
    def test_socket_survives_both_limits(self):
        for model in (CaptureModel(max_flows=2), CaptureModel(budget=20)):
            for key in ('ws', 'old', 'new'):
                flow = {'id': key}
                if key == 'ws':
                    flow['webSocket'] = {'state': 'open'}
                model.apply({'type': 'request', 'flow': flow}, 10)
            self.assertEqual(list(model.flows), ['ws', 'new'])
            model.apply({'type': 'webSocketMessage', 'flowID': 'ws', 'socketMessage': {'id': 'm'}}, 5)
            self.assertIn('ws', model.messages)
            self.assertLessEqual(model.bytes, model.budget)

    def test_all_open_is_bounded(self):
        m = CaptureModel(max_flows=1)
        for key in ('a', 'b'):
            m.apply({'type': 'request', 'flow': {'id': key, 'webSocket': {'state': 'open'}}}, 5)
        self.assertEqual(list(m.flows), ['b'])
        self.assertEqual(m.lost_connections, 1)

    def test_combined_filters(self):
        from portable.filters import matches, topic_matches, field
        flow = dict(method='POST', url='https://example.com/', statusCode=403, startedAt=1, endedAt=3,
                    responseBody=dict(text='{"data":[{"id":2}]}', byteCount=2048, mimeType='application/json'))
        messages = [({'mqtt': [{'topic': 'dev/1/status'}]}, 20)]
        self.assertTrue(matches(flow, messages, False, 'method:POST status:>=400 duration:>1s size:>=2kb json:data.0.id topic:dev/+/status -is:static'))
        self.assertFalse(matches(flow, messages, False, 'is:favorite'))
        self.assertFalse(topic_matches('$SYS/a', '#'))
        self.assertTrue(topic_matches('dev', 'dev/#'))
        self.assertEqual(field(flow['responseBody']['text'], 'data.0.id'), '2')

    def test_combined_query_skips_payloads_rejected_by_metadata(self):
        from portable.filters import matches
        from unittest.mock import patch
        import json
        flow = dict(method='GET', statusCode=200, responseBody=dict(text='{"a":null}'))
        with patch('portable.filters.json.loads', wraps=json.loads) as parse:
            for query in ('json:a status:>=400', '-json:a -method:GET', 'json:a is:error'):
                self.assertFalse(matches(flow, (), False, query))
            parse.assert_not_called()
        flow['statusCode'] = 503
        for query in ('json:a status:>=400', 'status:>=400 json:a', 'json:a -status:<400'):
            self.assertTrue(matches(flow, (), False, query))
        self.assertFalse(matches(flow, (), False, '-json:a'))
        self.assertTrue(matches(flow, (), False, '-json:missing'))

    def test_combined_search_respects_nested_json_and_numeric_units(self):
        from portable.filters import matches
        flow = dict(method='POST', statusCode=400, startedAt=1, endedAt=2.5,
                    requestBody=dict(text='{"data":"[{\\"id\\":0}]"}'),
                    responseBody=dict(text='invalid', byteCount=2048, mimeType='application/json'))
        query = 'json:data.0.id -duration:>1.5s size:>=2kb is:error'
        self.assertTrue(matches(flow, (), False, query))
        self.assertFalse(matches(flow, (), False, 'json:data.0.id status:invalid'))
        self.assertTrue(matches(flow, (), False, 'json:data.0.id -status:invalid'))
        self.assertFalse(matches(flow, (), False, 'json:data.0.missing'))

    def test_unfinished_body_search_keeps_requests_without_payloads(self):
        from portable.filters import matches
        self.assertTrue(matches({'method': 'GET'}, (), False, 'method:GET body:'))
        self.assertFalse(matches({'method': 'GET'}, (), False, 'method:GET body:query'))

    def test_high_volume(self):
        model = CaptureModel(max_flows=2000, max_messages=50)
        model.apply(dict(type='request', flow=dict(id='ws', webSocket=dict(state='open'))), 10)
        model.apply(dict(type='request', flow=dict(id='saved')), 5)
        model.favorites.add('saved')
        for i in range(100000):
            model.apply(dict(type='request', flow=dict(id=str(i))), 5)
            model.apply(dict(type='webSocketMessage', flowID='ws', socketMessage=dict(id=str(i))), 10)
        self.assertEqual(len(model.flows), 2000)
        self.assertEqual(model.dropped, 99950)
        self.assertEqual(model.lost_connections, 0)
        model.keep_favorites()
        self.assertEqual(list(model.flows), ['saved'])
        self.assertEqual(model.bytes, 5)

    def test_optional_reverse_listener(self):
        from portable.runtime import mqtt_args
        self.assertEqual(mqtt_args('', 11883, 8080), [])
        self.assertEqual(mqtt_args('mqtts://example.org', 11883, 8080)[-1], 'reverse:tls://example.org:8883@127.0.0.1:11883')
        for value in ['mqtt://localhost:11883', 'mqtt://a:0', 'mqtt://a:65536', 'mqtt://user@host', 'http://example.org', 'mqtt://a/path']:
            with self.assertRaises(ValueError):
                mqtt_args(value, 11883, 8080)
