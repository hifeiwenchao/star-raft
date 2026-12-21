import base64
import importlib.util
from pathlib import Path
import unittest

from mitmproxy import http, websocket
from mitmproxy.test import tflow


spec = importlib.util.spec_from_file_location("capture_addon", Path(__file__).with_name("capture_addon.py"))
addon = importlib.util.module_from_spec(spec)
spec.loader.exec_module(addon)


def packet(first, body=b""):
    length, encoded = len(body), bytearray()
    while True:
        digit = length % 128
        length //= 128
        encoded.append(digit | (128 if length else 0))
        if not length:
            return bytes([first]) + encoded + body


class MQTTTests(unittest.TestCase):
    def test_exact_packet_limit_preserves_next_packet_and_partial_header(self):
        publish = packet(0x30, b"\0\1tx")
        following = packet(0x30, b"\0\4nexty")
        for cut in (0, 1, 4):
            decoder = addon.MQTTDecoder()
            frames = decoder.feed(publish * 64 + following[:cut], True)
            self.assertEqual(len(frames), 64)
            self.assertEqual(decoder.feed(following[cut:], True)[0]["topic"], "next")
        decoder = addon.MQTTDecoder()
        warning = decoder.feed(publish * 65, True)[-1]
        self.assertEqual(warning["packetType"], "LIMIT")
        self.assertIn("客户端 → 服务端", warning["error"])
        self.assertEqual(decoder.feed(following, True), [])
        self.assertEqual(decoder.feed(following, False)[0]["topic"], "next")
        self.assertIn("服务端 → 客户端", decoder.feed(publish * 65, False)[-1]["error"])

    def test_subscription_preview_warns_only_for_omitted_topics(self):
        for count in (127, 128, 129):
            raw = packet(0x82, b"\0\1" + b"\0\1t\0" * count)
            result = addon.MQTTDecoder().feed(raw, True)[0]
            self.assertEqual(len(result["topics"]), min(count, 128))
            self.assertEqual("error" in result, count > 128)

    def test_split_coalesced_direction_and_publish(self):
        decoder = addon.MQTTDecoder()
        publish = packet(0x32, b"\0\5topic\0\7hello")
        self.assertEqual(decoder.feed(publish[:4], True), [])
        self.assertEqual(decoder.feed(packet(0xD0), False), [{"packetType": "PINGRESP"}])
        values = decoder.feed(publish[4:] + packet(0xC0), True)
        self.assertEqual(values[0], {"packetType": "PUBLISH", "topic": "topic", "qos": 1,
                                     "packetID": 7, "payloadText": "hello"})
        self.assertEqual(values[1]["packetType"], "PINGREQ")

    def test_v5_connect_publish_subscribe_and_credentials_not_parsed(self):
        decoder = addon.MQTTDecoder()
        connect = packet(0x10, b"\0\4MQTT\5\xc2\0\x3c\0\0\2id\0\4user\0\4pass")
        self.assertEqual(decoder.feed(connect, True), [{"packetType": "CONNECT"}])
        self.assertEqual(decoder.version, 5)
        result = decoder.feed(packet(0x30, b"\0\1t\2\x01\x01\xff\0"), True)[0]
        self.assertEqual(base64.b64decode(result["payloadBase64"]), b"\xff\0")
        self.assertEqual(decoder.feed(packet(0x82, b"\0\x09\0\0\3a/#\1"), True)[0],
                         {"packetType": "SUBSCRIBE", "packetID": 9, "topics": ["a/#"]})
        self.assertEqual(decoder.feed(packet(0x90, b"\0\x09\0\1"), False)[0]["packetID"], 9)

    def test_publish_retains_both_truncation_warnings(self):
        topic = b"t" * 513
        body = len(topic).to_bytes(2, "big") + topic + b"p" * 16385
        result = addon.MQTTDecoder().feed(packet(0x30, body), False)[0]
        self.assertIn("topic preview truncated", result["error"])
        self.assertIn("payload preview truncated", result["error"])

    def test_oversize_packet_skipped_without_losing_next_boundary(self):
        decoder = addon.MQTTDecoder(maximum=64)
        content = packet(0x30, b"x" * 100) + packet(0xC0)
        result = decoder.feed(content[:20], True)
        self.assertIn("limit", result[0]["error"])
        result += decoder.feed(content[20:], True)
        self.assertEqual(result[-1]["packetType"], "PINGREQ")
        self.assertLessEqual(len(decoder.buffers[True]), 64)

    def test_larger_publish_preview_and_split_packet(self):
        decoder = addon.MQTTDecoder()
        for length in (16384, 300000):
            content = packet(0x30, b"\0\1t" + b"a" * length)
            self.assertEqual(decoder.feed(content[:-1], True), [])
            result = decoder.feed(content[-1:], True)[0]
            self.assertEqual(len(result['payloadText']), 16384)
            self.assertEqual('error' in result, length > 16384)

    def test_malformed_and_flood_are_bounded(self):
        decoder = addon.MQTTDecoder()
        self.assertEqual(decoder.feed(b"\x30\xff\xff\xff\xff", True)[0]["packetType"], "INVALID")
        result = decoder.feed(packet(0xC0) * 100000, True)
        self.assertEqual(len(result), 65)
        self.assertEqual(decoder.feed(packet(0xC0), True), [])
        self.assertEqual(len(decoder.buffers[True]), 0)

    def test_invalid_flags_and_zero_packet_id(self):
        decoder = addon.MQTTDecoder()
        for content in (packet(0x80, b"\0\1"), packet(0x32, b"\0\1t\0\0"), packet(0x40, b"\0\0")):
            value = decoder.feed(content, True)[0]
            self.assertIn("error", value)
            self.assertNotIn("packetID", value)


class Writer:
    def __init__(self): self.events = []
    def submit(self, event): self.events.append(event)


class SocketTests(unittest.TestCase):
    def setUp(self):
        self.writer = Writer()
        self.capture = addon.CaptureAddon(writer=self.writer)
        self.flow = tflow.tflow(resp=True)
        self.flow.response = http.Response.make(101, b"", {"Upgrade": "websocket", "Sec-WebSocket-Protocol": "mqtt"})
        self.flow.websocket = websocket.WebSocketData()

    def test_lifecycle_incremental_capture_and_history_release(self):
        self.capture.websocket_start(self.flow)
        self.assertEqual(self.writer.events[-1]["flow"]["webSocket"]["state"], "open")
        self.assertIsNone(self.writer.events[-1]["flow"]["endedAt"])
        message = websocket.WebSocketMessage(2, True, packet(0x30, b"\0\1tvalue"), timestamp=123)
        self.flow.websocket.messages.append(message)
        self.capture.websocket_message(self.flow)
        event = self.writer.events[-1]
        self.assertEqual(event["type"], "webSocketMessage")
        self.assertEqual(event["flowID"], self.flow.id)
        self.assertEqual(event["socketMessage"]["mqtt"][0]["topic"], "t")
        self.assertEqual(self.flow.websocket.messages, [])
        self.assertEqual(message.content, packet(0x30, b"\0\1tvalue"))
        self.flow.websocket.close_code = 1000
        self.flow.websocket.close_reason = "done"
        self.flow.websocket.timestamp_end = 456
        self.capture.websocket_end(self.flow)
        snapshot = self.writer.events[-1]["flow"]
        self.assertEqual(snapshot["webSocket"]["closeCode"], 1000)
        self.assertEqual(snapshot["endedAt"], 456)
        self.assertNotIn("capture_mqtt", self.flow.metadata)

    def test_text_binary_size_and_exclusion(self):
        self.flow.response.headers.pop("sec-websocket-protocol")
        self.capture.websocket_start(self.flow)
        self.flow.websocket.messages.append(websocket.WebSocketMessage(1, False, b"a" * 150000))
        self.capture.websocket_message(self.flow)
        item = self.writer.events[-1]["socketMessage"]
        self.assertEqual(len(item["text"]), 131072)
        self.assertTrue(item["truncated"])
        self.assertEqual(item["byteCount"], 150000)
        self.assertNotIn("mqtt", item)
        self.flow.metadata["capture_record"] = False
        count = len(self.writer.events)
        self.flow.websocket.messages.append(websocket.WebSocketMessage(2, True, b"\x00\xff"))
        self.capture.websocket_message(self.flow)
        self.assertEqual(len(self.writer.events), count)
        self.assertEqual(self.flow.websocket.messages, [])

    def test_active_mqtt_decoder_budget_and_reuse(self):
        flows = []
        for _ in range(33):
            flow = tflow.tflow(resp=True)
            flow.response.headers["sec-websocket-protocol"] = "mqtt"
            flow.websocket = websocket.WebSocketData()
            self.capture.websocket_start(flow)
            flows.append(flow)
        self.assertEqual(len(self.capture.mqtt_decoders), 32)
        self.assertNotIn("capture_mqtt", flows[-1].metadata)
        flows[-1].websocket.messages.append(websocket.WebSocketMessage(2, True, b"\xc0\0"))
        self.capture.websocket_message(flows[-1])
        self.assertEqual(self.writer.events[-1]["socketMessage"]["mqtt"][0]["packetType"], "LIMIT")
        self.capture.websocket_end(flows[0])
        self.assertEqual(len(self.capture.mqtt_decoders), 31)
        self.capture.websocket_start(self.flow)
        self.assertEqual(len(self.capture.mqtt_decoders), 32)


if __name__ == "__main__": unittest.main()
