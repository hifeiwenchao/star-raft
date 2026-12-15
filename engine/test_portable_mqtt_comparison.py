import unittest

from portable.mqtt_comparison import compare


def publish(text, topic='sport', **extra):
    return dict(packetType='PUBLISH', topic=topic, payloadText=text, **extra)


class PortableMQTTComparisonTests(unittest.TestCase):
    def test_reordered_arrays(self):
        items = [{'id': 'a', 'mqtt': [publish('[{"id":1,"v":0},{"id":2,"v":3}]')]},
                 {'id': 'b', 'mqtt': [publish('[{"id":2,"v":3},{"id":1,"v":1}]')]}]
        _, _, diff = compare(items, 'b', 0)
        self.assertIn('$[id=1].v', diff)
        self.assertEqual(diff.count('变更'), 1)

    def test_previous_packet_can_share_frame_and_directions(self):
        frames = [{'id': 'old', 'mqtt': [publish('{"score":0}')]},
                  {'id': 'now', 'mqtt': [publish('{"score":1}'), publish('other', topic='news'),
                                         publish('{"score":2}'), publish('{"score":3}')]}]
        msg, index, diff = compare(frames, 'now', 2)
        self.assertEqual((msg['id'], index), ('now', 0))
        self.assertIn('变更  $.score\n  − 1\n  + 2', diff)

    def test_business_id_ignores_interleaved_matches_and_timestamp(self):
        frames = [{'id': 'one', 'mqtt': [publish('{"items":[{"id":1,"ts":1}],"removed":null}'),
                                         publish('{"items":[{"id":true}]}'),
                                         publish('{"items":[{"id":"1"}]}'),
                                         publish('{"items":[{"id":1,"ts":2}],"added":false}')]}]
        _, index, diff = compare(frames, 'one', 3, 'items.0.id', {'ts'})
        self.assertEqual(index, 0)
        self.assertIn('删除  $.removed', diff)
        self.assertIn('新增  $.added', diff)
        self.assertNotIn('ts', diff)
        with self.assertRaisesRegex(ValueError, '业务 ID'):
            compare(frames, 'one', 3, 'items.0.absent')

    def test_incomplete_topic_and_payload(self):
        warning = 'MQTT payload preview truncated to 4096 bytes'
        frames = [{'id': 'one', 'mqtt': [publish('ok'), publish('ok', error=warning)]}]
        self.assertIn('无法判断完整内容', compare(frames, 'one', 1)[2])
        frames[0]['mqtt'] = [publish('ok', topic='a' * 509, error=warning), publish('ok', topic='a' * 509)]
        with self.assertRaisesRegex(ValueError, '没有更早'):
            compare(frames, 'one', 1)

    def test_binary_and_plain_text_distinct(self):
        frames = [{'id': 'one', 'mqtt': [publish(None, payloadBase64='YQ=='), publish('YQ==')]}]
        self.assertIn('[Base64]', compare(frames, 'one', 1)[2])
