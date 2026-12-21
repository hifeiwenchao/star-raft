import unittest
from portable.capture_model import CaptureModel, EventInbox, memory_size


class RetentionTests(unittest.TestCase):
    def test_protocol_transport_and_static_types(self):
        from portable.filters import matches
        rows = [dict(scheme='https'), dict(scheme='https', webSocket=dict(state='open')),
                dict(scheme='https', webSocket=dict(state='closed', subprotocol='MQTTv3.1.1')),
                dict(scheme='mqtt', method='MQTT', webSocket=dict(state='open', subprotocol='mqtt')),
                dict(scheme='mqtts', method='MQTT', webSocket=dict(state='closed'))]
        for key, expected in [('http', [0]), ('ws', [1, 2]), ('websocket', [1, 2]), ('mqtt', [2, 3, 4])]:
            self.assertEqual([i for i, row in enumerate(rows) if matches(row, (), False, 'protocol:'+key)], expected)
        for mime in ('image/png', ' Image/PNG ', 'TEXT/CSS; charset=utf-8', 'Application/JavaScript', 'font/woff2'):
            row = dict(responseBody=dict(mimeType=mime))
            self.assertTrue(matches(row, (), False, 'is:static'))
            self.assertFalse(matches(row, (), False, 'type:image -is:static'))
        for mime in ('text/cssx', 'application/javascript+json', 'application/json'):
            self.assertFalse(matches(dict(responseBody=dict(mimeType=mime)), (), False, 'is:static'))

    def test_subscription_topics_match_individually_and_respect_system_prefix(self):
        from portable.filters import matches
        for kind in ('SUBSCRIBE', 'UNSUBSCRIBE'):
            packet = dict(packetType=kind, topics=['other', 'dev/1', '$SYS/info'])
            messages = [(dict(mqtt=[packet, dict(packetType='PINGREQ')]), 42)]
            for query in ('topic:dev/#', 'topic:dev/+', 'topic:$SYS/#', '-topic:missing/#'):
                self.assertTrue(matches({}, messages, False, query))
            packet['topics'] = ['$SYS/info']
            self.assertFalse(matches({}, messages, False, 'topic:#'))

    def test_terminal_state_follows_tail_events_and_releases_live_slots(self):
        for state in ('stopped', 'failed'):
            inbox = EventInbox()
            model = CaptureModel(max_flows=100)
            for i in range(100):
                inbox.put(dict(type='request', flow=dict(id=str(i), webSocket=dict(state='open'))))
            final = dict(id='0', webSocket=dict(state='closed', closeCode=1000, endedAt=12), endedAt=12)
            inbox.put(dict(type='update', flow=final))
            inbox.put(dict(type='runtimeState', state=state))
            first, _ = inbox.drain()
            self.assertEqual(len(first), 64)
            last, _ = inbox.drain()
            self.assertEqual(last[-1][0]['type'], 'runtimeState')
            for event, size in first + last[:-1]:
                model.apply(event, size)
            changed, evictions = model.finish_capture(state)
            self.assertEqual(len(changed), 99)
            self.assertFalse(evictions)
            self.assertEqual(model.flows['0'], final)
            self.assertTrue(all(f['webSocket']['state'] == 'closed' for f in model.flows.values()))
            self.assertNotIn('closeCode', model.flows['1']['webSocket'])
            self.assertEqual(model.flows['1']['captureEndReason'], state)
            model.apply(dict(type='request', flow=dict(id='new')), 100)
            self.assertIn('new', model.flows)
            self.assertEqual(model.lost_connections, 0)
            self.assertEqual(model.bytes, sum(model.sizes.values()))

    def test_pause_retains_only_existing_terminal_metadata(self):
        from portable.filters import matches
        model = CaptureModel()
        for fid in ('http', 'err', 'ws', 'pending'):
            row = dict(id=fid, requestHeaders=[], responseHeaders=[], startedAt=1)
            if fid == 'ws':
                row['webSocket'] = dict(state='open', subprotocol='mqtt')
            if fid == 'pending':
                row['responseBody'] = dict(truncated=True, truncationReason='streamInProgress')
            model.apply(dict(type='request', flow=row), memory_size(row))
        hidden = dict(responseBody=dict(text='secret'), requestHeaders=[dict(name='secret')],
                      responseHeaders=[dict(name='secret')], reason='secret')
        for fid in ('http', 'new'):
            model.apply_paused(dict(type='response', flow=dict(id=fid, statusCode=503, endedAt=3, **hidden)))
        model.apply_paused(dict(type='error', flow=dict(id='err', error='secret', endedAt=4, **hidden)))
        model.apply_paused(dict(type='update', flow=dict(id='pending', statusCode=200, **hidden)))
        model.apply_paused(dict(type='update', flow=dict(id='ws', webSocket=dict(
            state='closed', closeCode=1000, endedAt=5, closeReason='secret'), **hidden)))
        self.assertNotIn('new', model.flows)
        self.assertNotIn('secret', str(model.flows))
        self.assertEqual(model.flows['http']['statusCode'], 503)
        self.assertTrue(matches(model.flows['http'], (), False, 'is:error'))
        self.assertEqual(model.flows['http']['captureEndReason'], 'paused')
        self.assertTrue(model.flows['err']['error'])
        self.assertEqual(model.flows['ws']['webSocket'], dict(state='closed', subprotocol='mqtt', closeCode=1000, endedAt=5))
        self.assertNotIn('statusCode', model.flows['pending'])
        changed, _ = model.finish_capture('stopped')
        self.assertEqual(set(changed), {'pending'})
        self.assertEqual(model.flows['pending']['responseBody']['truncationReason'], 'interruptedBody')
        self.assertNotIn('endedAt', model.flows['pending'])
        self.assertFalse(matches(model.flows['pending'], (), False, 'is:error'))
        self.assertFalse(model.finish_capture('failed')[0])

    def test_pause_ends_before_inbox_drained_does_not_leak_payloads(self):
        inbox = EventInbox()
        inbox.set_paused(True)
        inbox.put(dict(type='request', flow=dict(id='ignored')))
        inbox.put(dict(type='webSocketMessage', flowID='old', socketMessage=dict(text='secret')))
        inbox.put(dict(type='response', flow=dict(id='old', statusCode=503, endedAt=5, responseBody=dict(text='secret'))))
        inbox.set_paused(False)
        batch, _ = inbox.drain()
        self.assertEqual(len(batch), 1)
        self.assertTrue(batch[0][0]['paused'])
        self.assertNotIn('secret', str(batch))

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
