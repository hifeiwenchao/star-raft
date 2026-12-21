import base64
import contextlib
import gzip
import importlib.util
import io
import json
from pathlib import Path
import unittest

from mitmproxy import http
from mitmproxy.test import tflow


class CaptureTests(unittest.TestCase):
    def setUp(self):
        path = Path(__file__).with_name("capture_addon.py")
        self.assertTrue(path.exists(), "Capture addon is not implemented")
        spec = importlib.util.spec_from_file_location("capture_addon", path)
        self.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.module)
        class ImmediateWriter:
            def submit(self, event):
                print(json.dumps(event, ensure_ascii=False, separators=(",", ":")))
            def close(self):
                pass
        self.addon = self.module.CaptureAddon(writer=ImmediateWriter())

    def event(self, hook, flow=None):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            getattr(self.addon, hook)(flow) if flow else getattr(self.addon, hook)()
        return [json.loads(line) for line in output.getvalue().splitlines()]

    def test_excluded_reverse_stream_does_not_accumulate_messages(self):
        from types import SimpleNamespace
        from unittest.mock import Mock
        mode = SimpleNamespace(scheme='tcp', full_spec='reverse:tcp://localhost:1883', address=('localhost', 1883))
        flow = SimpleNamespace(client_conn=SimpleNamespace(proxy_mode=mode), metadata={}, messages=[object()])
        self.addon.settings = Mock()
        self.addon.settings.get.return_value.records.return_value = False
        self.assertEqual(self.event('tcp_start', flow), [])
        self.assertEqual(self.event('tcp_message', flow), [])
        self.assertEqual(flow.messages, [])
        flow.metadata.clear()
        flow.messages.append(object())
        self.event('tcp_message', flow)
        self.assertEqual(len(flow.messages), 1)

    def test_ready_and_full_response_snapshot(self):
        self.assertEqual(self.event("running"), [{"type": "ready"}])
        flow = tflow.tflow()
        flow.request = http.Request.make("POST", "https://example.com/a?q=1", b'{"a":1}', {"Content-Type": "application/json"})
        flow.request.headers.add("X-Multi", "first")
        flow.request.headers.add("X-Multi", "second")
        request = self.event("request", flow)[0]
        self.assertEqual(request["flow"]["requestBody"]["text"], '{"a":1}')
        self.assertIsNone(request["flow"]["statusCode"])
        flow.response = http.Response.make(201, b"created", {"Content-Type": "text/plain"})
        response = self.event("response", flow)[0]
        snapshot = response["flow"]
        self.assertEqual(response["type"], "response")
        self.assertEqual(snapshot["id"], request["flow"]["id"])
        self.assertEqual(snapshot["statusCode"], 201)
        self.assertEqual(snapshot["requestBody"], request["flow"]["requestBody"])
        self.assertEqual(snapshot["responseBody"]["text"], "created")
        self.assertEqual([h["value"] for h in snapshot["requestHeaders"] if h["name"] == "X-Multi"], ["first", "second"])

    def test_gzip_is_decoded_and_decoded_size_reported(self):
        flow = tflow.tflow()
        payload = '{"message":"你好"}'.encode()
        flow.response = http.Response.make(200, b"", {"Content-Type": "application/json", "Content-Encoding": "gzip"})
        flow.response.raw_content = gzip.compress(payload)
        body = self.event("response", flow)[0]["flow"]["responseBody"]
        self.assertEqual(body["text"], payload.decode())
        self.assertEqual(body["byteCount"], len(payload))
        self.assertEqual(body["wireByteCount"], len(flow.response.raw_content))
        self.assertIsNone(body["base64"])

    def test_binary_and_text_limits(self):
        for payload, mime, binary in [(b"\x00\xff\x80" * 500000, "image/png", True), ("你".encode() * 400000, "text/plain; charset=utf-8", False)]:
            with self.subTest(mime=mime):
                flow = tflow.tflow()
                flow.response = http.Response.make(200, payload, {"Content-Type": mime})
                body = self.event("response", flow)[0]["flow"]["responseBody"]
                self.assertEqual(body["byteCount"], len(payload))
                self.assertTrue(body["truncated"])
                if binary:
                    self.assertEqual(base64.b64decode(body["base64"]), payload[:1048576])
                    self.assertIsNone(body["text"])
                else:
                    self.assertLessEqual(len(body["text"].encode()), 1048576)
                    self.assertNotIn("\ufffd", body["text"])

    def test_missing_empty_and_invalid_text_bodies(self):
        flow = tflow.tflow()
        flow.response = http.Response.make(204, b"", {})
        body = self.event("response", flow)[0]["flow"]["responseBody"]
        self.assertEqual(body["byteCount"], 0)
        self.assertFalse(body["truncated"])
        flow.response.raw_content = None
        self.assertIsNone(self.event("response", flow)[0]["flow"]["responseBody"])
        flow.response = http.Response.make(200, b"\xff\x00", {"Content-Type": "text/plain; charset=utf-8"})
        body = self.event("response", flow)[0]["flow"]["responseBody"]
        self.assertIsNone(body["text"])
        self.assertEqual(body["base64"], "/wA=")

    def test_failed_flow_and_certificate_requests(self):
        flow = tflow.tflow(err=True)
        event = self.event("error", flow)[0]
        self.assertEqual(event["type"], "error")
        self.assertTrue(event["flow"]["error"])
        self.assertIsNotNone(event["flow"]["endedAt"])
        flow.request = http.Request.make("GET", "http://mitm.it/")
        self.assertEqual(self.event("request", flow), [])
        self.assertEqual(self.event("error", flow), [])


class StreamTests(unittest.TestCase):
    setUp = CaptureTests.setUp
    event = CaptureTests.event
    def test_stream_tees_full_gzip_and_retains_only_limit(self):
        flow = tflow.tflow()
        payload = b"hello " * 400000
        wire = gzip.compress(payload)
        flow.response = http.Response.make(200, b"", {"Content-Type": "text/plain", "Content-Encoding": "gzip"})
        self.event("responseheaders", flow)
        flow.response.stream.on_progress = None
        outgoing = b""
        for start in range(0, len(wire), 17):
            outgoing += flow.response.stream(wire[start:start + 17])
        outgoing += flow.response.stream(b"")
        self.assertEqual(outgoing, wire)
        flow.response.raw_content = None
        body = self.event("response", flow)[0]["flow"]["responseBody"]
        self.assertEqual(body["byteCount"], len(payload))
        self.assertEqual(body["wireByteCount"], len(wire))
        self.assertEqual(len(body["text"]), 1048576)
        self.assertTrue(body["truncated"])

    def test_brotli_stream_and_corrupt_gzip_do_not_change_network_bytes(self):
        import brotli
        from mitmproxy.net.encoding import zstd

        for encoding, wire, expected, binary in [
            ("br", brotli.compress("你好".encode() * 400000), "你好".encode() * 400000, False),
            ("zstd", zstd.compress(b"zstd body " * 200000), b"zstd body " * 200000, False),

            ("gzip", b"invalid compressed bytes", b"invalid compressed bytes", True),
        ]:
            with self.subTest(encoding=encoding):
                flow = tflow.tflow()
                flow.response = http.Response.make(200, b"", {"Content-Type": "text/plain", "Content-Encoding": encoding})
                self.event("responseheaders", flow)
                flow.response.stream.on_progress = None
                self.assertEqual(flow.response.stream(wire), wire)
                self.assertEqual(flow.response.stream(b""), b"")
                flow.response.raw_content = None
                body = self.event("response", flow)[0]["flow"]["responseBody"]
                self.assertEqual(body["byteCount"], len(expected))
                self.assertEqual(body["text"] is None, binary)

    def test_request_headers_appear_before_upload_body_update(self):
        flow = tflow.tflow()
        flow.request = http.Request.make("POST", "https://example.com/upload", b"", {"Content-Type": "text/plain"})
        initial = self.event("requestheaders", flow)[0]
        self.assertEqual(initial["type"], "request")
        self.assertEqual(initial["flow"]["requestBody"]["byteCount"], 0)
        payload = b"upload payload"
        flow.request.stream.on_progress = None
        self.assertEqual(flow.request.stream(payload), payload)
        flow.request.stream(b"")
        flow.request.raw_content = None
        complete = self.event("request", flow)[0]
        self.assertEqual(complete["type"], "update")
        self.assertEqual(complete["flow"]["requestBody"]["text"], payload.decode())

class CompressionAndProgressTests(unittest.TestCase):
    setUp = CaptureTests.setUp
    event = CaptureTests.event

    def collect(self, encoding, wire, split):
        collector = self.module.BodyCollector(encoding)
        for start in range(0, len(wire), split):
            self.assertEqual(collector(wire[start:start + split]), wire[start:start + split])
        self.assertEqual(collector(b""), b"")
        return collector

    def body(self, collector, encoding):
        response = http.Response.make(200, b"", {"Content-Type": "text/plain", "Content-Encoding": encoding})
        return self.module._body(response, collector)

    def test_concatenated_gzip_members_and_zstd_frames(self):
        from mitmproxy.net.encoding import zstd
        for encoding, compress in [("gzip", gzip.compress), ("zstd", zstd.compress)]:
            wire = compress(b"first") + compress(b"second")
            for split in (1, len(wire)):
                with self.subTest(encoding=encoding, split=split):
                    body = self.body(self.collect(encoding, wire, split), encoding)
                    self.assertEqual(body["text"], "firstsecond")
                    self.assertEqual(body["byteCount"], 11)
                    self.assertEqual(body["wireByteCount"], len(wire))
                    self.assertFalse(body["truncated"])

    def test_incomplete_compression_is_marked_only_at_eof(self):
        import brotli
        import zlib
        from mitmproxy.net.encoding import zstd
        for encoding, compress in [("gzip", gzip.compress), ("deflate", zlib.compress), ("br", brotli.compress), ("zstd", zstd.compress)]:
            wire = compress(b"hello world " * 10000)[:-2]
            collector = self.module.BodyCollector(encoding)
            collector(wire)
            self.assertNotEqual(self.body(collector, encoding).get("truncationReason"), "incompleteEncoding")
            collector(b"")
            body = self.body(collector, encoding)
            self.assertTrue(body["truncated"])
            self.assertEqual(body["truncationReason"], "incompleteEncoding")
            self.assertEqual(base64.b64decode(body["base64"]), wire)

    def test_invalid_compression_reports_reason_and_preserves_raw(self):
        wire = b"invalid compressed bytes"
        body = self.body(self.collect("gzip", wire, 3), "gzip")
        self.assertEqual(body["truncationReason"], "invalidEncoding")
        self.assertEqual(base64.b64decode(body["base64"]), wire)

    def test_open_sse_publishes_headers_and_first_body_before_eof(self):
        flow = tflow.tflow()
        flow.response = http.Response.make(200, b"", {"Content-Type": "text/event-stream"})
        header = self.event("responseheaders", flow)[0]
        self.assertEqual(header["type"], "update")
        self.assertEqual(header["flow"]["statusCode"], 200)
        self.assertIsNone(header["flow"]["endedAt"])
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            flow.response.stream(b"data: hello\n\n")
        event = json.loads(output.getvalue())
        self.assertEqual(event["flow"]["responseBody"]["text"], "data: hello\n\n")
        self.assertIsNone(event["flow"]["endedAt"])
        self.assertTrue(event["flow"]["responseBody"]["truncated"])
        self.assertEqual(event["flow"]["responseBody"]["truncationReason"], "streamInProgress")
        final = self.event("response", flow)[0]["flow"]["responseBody"]
        self.assertFalse(final["truncated"])
        self.assertIsNone(final["truncationReason"])

    def test_slow_upload_prefix_is_incomplete_until_request_finishes(self):
        flow = tflow.tflow()
        flow.request = http.Request.make("POST", "https://example.com/upload", b"", {"Content-Type": "text/plain"})
        self.event("requestheaders", flow)
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            flow.request.stream(b"prefix")
        body = json.loads(output.getvalue())["flow"]["requestBody"]
        self.assertEqual(body["text"], "prefix")
        self.assertTrue(body["truncated"])
        self.assertEqual(body["truncationReason"], "streamInProgress")
        final = self.event("request", flow)[0]["flow"]["requestBody"]
        self.assertFalse(final["truncated"])
        self.assertIsNone(final["truncationReason"])

    def test_error_marks_only_unfinished_bodies_and_preserves_encoding_reason(self):
        for encoding, wire, expected in [
            ("", b"prefix", "interruptedBody"),
            ("gzip", gzip.compress(b"payload")[:-2], "incompleteEncoding"),
            ("gzip", b"invalid gzip", "invalidEncoding"),
        ]:
            with self.subTest(encoding=encoding):
                flow = tflow.tflow(err=True)
                self.event("requestheaders", flow)
                self.event("request", flow)
                flow.response = http.Response.make(200, b"", {"Content-Type": "text/plain", "Content-Encoding": encoding})
                self.event("responseheaders", flow)
                flow.response.stream.on_progress = None
                self.assertEqual(flow.response.stream(wire), wire)
                event = self.event("error", flow)[0]["flow"]
                self.assertFalse(event["requestBody"]["truncated"])
                self.assertTrue(event["responseBody"]["truncated"])
                self.assertEqual(event["responseBody"]["truncationReason"], expected)
        flow = tflow.tflow(err=True)
        self.event("requestheaders", flow)
        flow.request.stream.on_progress = None
        flow.request.stream(b"partial upload")
        event = self.event("error", flow)[0]["flow"]
        self.assertEqual(event["requestBody"]["truncationReason"], "interruptedBody")
        self.assertIsNone(event["responseBody"])

    def test_progress_is_throttled_and_final_event_is_always_sent(self):
        from unittest.mock import patch
        flow = tflow.tflow()
        flow.response = http.Response.make(200, b"", {"Content-Type": "text/plain"})
        self.event("responseheaders", flow)
        output = io.StringIO()
        with patch.object(self.module.time, "monotonic", return_value=1.0), contextlib.redirect_stdout(output):
            for _ in range(2000):
                flow.response.stream(b"a" * 1024)
            flow.response.stream(b"")
            self.addon.response(flow)
        events = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertEqual([e["type"] for e in events], ["update", "response"])
        self.assertEqual(events[-1]["flow"]["responseBody"]["byteCount"], 2000 * 1024)
        self.assertEqual(events[-1]["flow"]["responseBody"]["truncationReason"], "bodyLimit")

    def test_pending_progress_is_delivered_when_stream_pauses(self):
        import asyncio

        async def check():
            flow = tflow.tflow()
            flow.response = http.Response.make(200, b"", {"Content-Type": "text/event-stream"})
            self.event("responseheaders", flow)
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                flow.response.stream(b"first")
                flow.response.stream(b"second")
                await asyncio.sleep(0.25)
                flow.response.stream(b"third")
                flow.response.stream(b"")
                self.addon.response(flow)
                await asyncio.sleep(0.25)
            events = [json.loads(line) for line in output.getvalue().splitlines()]
            self.assertEqual([e["type"] for e in events], ["update", "update", "response"])
            self.assertEqual(events[1]["flow"]["responseBody"]["text"], "firstsecond")
            self.assertEqual(events[-1]["flow"]["responseBody"]["text"], "firstsecondthird")

        asyncio.run(check())


class ProxyRulesTests(unittest.TestCase):
    setUp = CaptureTests.setUp
    event = CaptureTests.event

    def test_location_matching(self):
        cases = [
            ("example.com", "https://example.com:8443/a", True),
            ("https://*.example.com:*/api/*", "https://example.com:8443/api/a", True),
            ("https://*.example.com:*/api/*", "https://a.example.com/api/a", True),
            ("https://*.example.com", "https://badexample.com/", False),
            ("https://example.com", "https://example.com:8443/", False),
            ("http://127.0.0.1:80/a", "http://127.0.0.1/a?x=1", True),
        ]
        for pattern, url, expected in cases:
            with self.subTest(pattern=pattern, url=url):
                self.assertEqual(self.module.Location(pattern).matches(url), expected)

    def test_mapping_preserves_original_snapshot_and_query(self):
        settings = {"mappingEnabled": True, "mappings": [{"id": "1", "enabled": True,
            "fromURL": "https://*.example.com:443/api/*", "toURL": "http://127.0.0.1:8000/v1/", "preserveHost": False}], "includes": [], "excludes": []}
        self.addon.settings.current = self.module.ProxySettings(settings)
        flow = tflow.tflow()
        flow.request = http.Request.make("POST", "https://example.com/api/items?q=1", b"body", {"X-Test": "keep"})
        event = self.event("requestheaders", flow)[0]["flow"]
        self.assertEqual(flow.request.url, "http://127.0.0.1:8000/v1/items?q=1")
        self.assertEqual(flow.request.headers["host"], "127.0.0.1:8000")
        self.assertEqual(event["url"], "https://example.com/api/items?q=1")
        self.assertEqual(event["host"], "example.com")
        self.assertEqual(event["mappedURL"], flow.request.url)
        self.assertEqual(flow.request.raw_content, b"body")
        self.assertEqual(flow.request.headers["X-Test"], "keep")

    def test_recording_decision_is_fixed_and_exclusion_keeps_mapping(self):
        settings = {"mappingEnabled": True, "mappings": [{"id":"m", "enabled":True,
            "fromURL":"https://example.com/*", "toURL":"http://127.0.0.1:8000/", "preserveHost": True}],
            "includes":[{"id":"i", "enabled":True,"location":"example.com"}],
            "excludes":[{"id":"e", "enabled":True,"location":"https://example.com/private*"}]}
        self.addon.settings.current = self.module.ProxySettings(settings)
        flow = tflow.tflow()
        flow.request = http.Request.make("GET", "https://example.com/private", headers={"Host":"example.com"})
        self.assertEqual(self.event("requestheaders", flow), [])
        self.assertEqual(flow.request.url, "http://127.0.0.1:8000/private")
        self.assertEqual(flow.request.headers["host"], "example.com")
        self.assertNotIn("capture_request", flow.metadata)
        self.assertIs(flow.request.stream, True)
        flow.response = http.Response.make(200, b"", {"Content-Type": "text/event-stream"})
        self.assertEqual(self.event("responseheaders", flow), [])
        self.assertIs(flow.response.stream, True)
        self.assertNotIn("capture_response", flow.metadata)
        self.addon.settings.current = self.module.ProxySettings({})
        self.assertEqual(self.event("request", flow), [])
        self.assertEqual(self.event("error", flow), [])
        cert = tflow.tflow()
        cert.request = http.Request.make("GET", "https://mitm.it/")
        self.assertEqual(self.event("requestheaders", cert), [])
        self.assertEqual(cert.request.host, "mitm.it")

    def test_reload_is_atomic_and_invalid_rules_keep_previous(self):
        import tempfile
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            path.write_text(json.dumps({"includes":[{"id":"i","enabled":True,"location":"example.com"}]}))
            with patch.dict(self.module.os.environ, {"STAR_RAFT_PROXY_SETTINGS": str(path)}):
                loader = self.module.SettingsLoader()
                self.assertFalse(loader.get().records("http://other.com/"))
                path.write_text('{"includes":[{"location":"https://bad*host"}]}')
                with contextlib.redirect_stderr(io.StringIO()):
                    self.assertFalse(loader.get().records("http://other.com/"))
                path.write_text(json.dumps({"excludes":[{"id":"e","enabled":True,"location":"example.com"}]}))
                self.assertTrue(loader.get().records("http://other.com/"))
                self.assertFalse(loader.get().records("http://example.com/"))

    def test_loader_keeps_last_good_rules_after_invalid_target_or_excessive_nesting(self):
        import tempfile
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            path.write_text('{"includes":[{"id":"first","location":"one.test"}]}')
            events = []
            with patch.dict(self.module.os.environ, {"STAR_RAFT_PROXY_SETTINGS": str(path)}):
                loader = self.module.SettingsLoader(events.append)
            original = loader.get()
            path.write_text('{"mappings":[{"id":"m","fromURL":"http://one.test/","toURL":17}]}')
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertIs(loader.get(), original)
                self.assertFalse(events[-1]["settingsLoaded"])
            path.write_text('{"unused":[]}')
            with patch.object(json, "loads", side_effect=RecursionError("nesting limit")), contextlib.redirect_stderr(io.StringIO()):
                self.assertIs(loader.get(), original)
                self.assertFalse(events[-1]["settingsLoaded"])
            path.write_text('{"includes":[{"id":"second","location":"two.test"}]}')
            self.assertTrue(loader.get().records("https://two.test/"))
            self.assertTrue(events[-1]["settingsLoaded"])

    def test_reload_caches_the_file_actually_read_during_atomic_replacement(self):
        import tempfile
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            path.write_text("{}")
            replacement = path.with_suffix(".tmp")
            replacement.write_text('{"includes":[{"id":"i","location":"one.test"}]}')
            events = []
            with patch.dict(self.module.os.environ, {"STAR_RAFT_PROXY_SETTINGS": str(path)}):
                loader = self.module.SettingsLoader(events.append)
            original_read = loader._read_snapshot

            def replace_then_read(settings_path):
                replacement.replace(settings_path)
                return original_read(settings_path)

            with patch.object(loader, "_read_snapshot", side_effect=replace_then_read):
                self.assertFalse(loader.get().records("https://two.test/"))
            self.assertFalse(loader.get().records("https://two.test/"))
            self.assertEqual(len(events), 1)

    def test_transient_settings_failure_retries_unchanged_file_after_delay(self):
        import tempfile
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            path.write_text('{"includes":[{"id":"i","location":"example.com"}]}')
            with patch.dict(self.module.os.environ, {"STAR_RAFT_PROXY_SETTINGS": str(path)}):
                loader = self.module.SettingsLoader()
            original_read = loader._read_snapshot
            with patch.object(self.module.time, "monotonic", return_value=10) as clock, \
                    patch.object(loader, "_read_snapshot", side_effect=[OSError("temporarily busy"), original_read(path)]) as read, \
                    contextlib.redirect_stderr(io.StringIO()):
                self.assertTrue(loader.get().records("http://other.com/"))
                self.assertIsNone(loader.signature)
                clock.return_value = 14
                loader.get()
                self.assertEqual(read.call_count, 1)
                clock.return_value = 15
                self.assertFalse(loader.get().records("http://other.com/"))
                self.assertEqual(read.call_count, 2)

    def test_settings_status_reports_actual_digest_and_failed_reload(self):
        import hashlib
        import tempfile
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            raw = b'{"includes":[{"id":"i","location":"example.com"}]}'
            path.write_bytes(raw)
            events = []
            with patch.dict(self.module.os.environ, {"STAR_RAFT_PROXY_SETTINGS": str(path)}):
                loader = self.module.SettingsLoader(events.append)
            loader.get()
            loader.get()
            self.assertEqual(len(events), 1)
            self.assertEqual(events[0]["type"], "proxySettingsStatus")
            self.assertTrue(events[0]["settingsLoaded"])
            self.assertEqual(events[0]["settingsDigest"], hashlib.sha256(raw).hexdigest())
            path.write_bytes(b'{invalid')
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertFalse(loader.get().records("http://other.com/"))
            self.assertFalse(events[-1]["settingsLoaded"])
            self.assertEqual(events[-1]["settingsDigest"], hashlib.sha256(b'{invalid').hexdigest())

    def test_settings_stat_recovery_reports_cached_success_without_retry_delay(self):
        import hashlib
        import tempfile
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            raw = b'{"includes":[{"id":"i","location":"example.com"}]}'
            path.write_bytes(raw)
            events = []
            with patch.dict(self.module.os.environ, {"STAR_RAFT_PROXY_SETTINGS": str(path)}):
                loader = self.module.SettingsLoader(events.append)
            with patch.object(self.module.time, "monotonic", return_value=10), \
                    contextlib.redirect_stderr(io.StringIO()):
                original = loader.get()
                with patch.object(Path, "stat", side_effect=OSError("temporarily busy")):
                    self.assertIs(loader.get(), original)
                    loader.get()  # Repeated failures remain rate limited.
                self.assertEqual([event["settingsLoaded"] for event in events], [True, False])
                self.assertIs(loader.get(), original)
                loader.get()  # Stable recovery does not emit duplicate success.
            self.assertEqual([event["settingsLoaded"] for event in events], [True, False, True])
            self.assertEqual(events[-1]["settingsDigest"], hashlib.sha256(raw).hexdigest())
            self.assertIsNone(loader.failed_signature)
            self.assertEqual(loader.retry_after, 0)

    def test_settings_reload_runs_without_requests_and_stops_on_shutdown(self):
        import asyncio
        import tempfile
        from unittest.mock import patch

        async def check(path):
            resume = asyncio.Event()
            original_sleep = asyncio.sleep

            async def controlled_sleep(delay):
                await resume.wait()
                resume.clear()

            with patch.dict(self.module.os.environ, {"STAR_RAFT_PROXY_SETTINGS": str(path)}):
                self.addon.settings = self.module.SettingsLoader(self.addon.writer.submit)
            with patch.object(self.module.asyncio, "sleep", controlled_sleep):
                events = self.event("running")
                self.assertEqual([event["type"] for event in events], ["ready", "proxySettingsStatus"])
                self.assertTrue(events[-1]["settingsLoaded"])
                path.write_text('{"includes":[{"id":"i","location":"example.com"}]}')
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    resume.set()
                    await original_sleep(0)
                self.assertTrue(json.loads(output.getvalue())["settingsLoaded"])
                self.assertFalse(self.addon.settings.current.records("http://other.com/"))
                self.addon.done()
                await asyncio.gather(self.addon.settings_task, return_exceptions=True)
                self.assertTrue(self.addon.settings_task.cancelled())

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            path.write_text('{}')
            asyncio.run(check(path))

    def test_mapping_exact_root_query_override_and_first_rule_only(self):
        root = self.module.Mapping({"fromURL":"https://example.com", "toURL":"http://target.test/new?override=1"})
        self.assertIsNone(root.rewrite("https://example.com/path"))
        self.assertEqual(root.rewrite("https://example.com/?old=1"), "http://target.test/new?override=1")
        query = self.module.Mapping({"fromURL":"https://example.com/api/*?x=1", "toURL":"http://target.test/v1/"})
        self.assertIsNone(query.rewrite("https://example.com/api/a?x=2"))
        self.assertEqual(query.rewrite("https://example.com/api/a?x=1"), "http://target.test/v1/a?x=1")
        self.addon.settings.current = self.module.ProxySettings({"mappingEnabled":True,"mappings":[
            {"id":"first","fromURL":"https://example.com/*","toURL":"http://target.test/"},
            {"id":"chain","fromURL":"http://target.test/*","toURL":"http://wrong.test/"}]})
        flow = tflow.tflow()
        flow.request = http.Request.make("GET", "https://example.com/a")
        self.event("requestheaders", flow)
        self.assertEqual(flow.request.host, "target.test")
        self.addon.settings.current = self.module.ProxySettings({"excludes":[{"id":"e","location":"example.com"}]})
        self.assertEqual(self.event("request", flow)[0]["flow"]["url"], "https://example.com/a")

    def test_preserve_host_keeps_authority_but_not_target_sni_host(self):
        self.addon.settings.current = self.module.ProxySettings({"mappingEnabled":True,"mappings":[
            {"id":"first","fromURL":"https://example.com/*","toURL":"https://target.test/","preserveHost":True}]})
        flow = tflow.tflow()
        flow.request = http.Request.make("GET", "https://example.com/a", headers={"Host":"example.com"})
        event = self.event("requestheaders", flow)[0]["flow"]
        self.assertEqual(flow.request.host, "target.test")
        self.assertEqual(flow.request.host_header, "example.com")
        self.assertEqual(event["mappedURL"], "https://target.test/a")

    def test_invalid_ports_recording_query_and_large_file_are_rejected(self):
        for value in ("https://例子.测试/a", "http://127.0.0.1/测试"):
            with self.subTest(unicode=value), self.assertRaises(ValueError):
                self.module.Location(value)
            for source, target in [(value, "http://target.test/"), ("http://source.test/*", value)]:
                with self.assertRaises(ValueError):
                    self.module.Mapping({"fromURL":source, "toURL":target})
        for location in ("http://host:0", "host:0", "https://host:", "host:"):
            with self.subTest(location=location), self.assertRaises(ValueError):
                self.module.Location(location)
        with self.assertRaises(ValueError):
            self.module.ProxySettings({"includes":[{"id":"i", "location":"https://host/a?x=1"}]})
        import tempfile
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            path.write_text(" " * (1024 * 1024 + 1))
            with patch.dict(self.module.os.environ, {"STAR_RAFT_PROXY_SETTINGS": str(path)}):
                loader = self.module.SettingsLoader()
            with patch.object(loader, "_read_snapshot", side_effect=AssertionError("must not read oversized file")), contextlib.redirect_stderr(io.StringIO()):
                loader.get()
            path.write_text("{invalid")
            with patch.object(loader, "_read_snapshot", wraps=loader._read_snapshot) as read, contextlib.redirect_stderr(io.StringIO()):
                loader.get()
                loader.get()
                self.assertEqual(read.call_count, 1)


class ResourceAndOutputTests(unittest.TestCase):
    setUp = CaptureTests.setUp

    def test_control_preempts_only_required_slots_and_reports_skipped_breakpoints(self):
        writer = self.module.EventWriter(sink=io.StringIO(), maximum_events=6, maximum_bytes=65536)
        self.addCleanup(writer.close)
        # Hold the writer thread until the full batch has been submitted.
        with writer.condition:
            for i in range(6):
                self.assertTrue(writer.submit(dict(type='update', flow=dict(id=str(i)))))
            self.assertTrue(writer.submit(dict(type='breakpoint', breakpointID='first')))
            self.assertEqual(writer.dropped, 2)
            self.assertTrue(writer.submit(dict(type='breakpoint', breakpointID='second')))
            self.assertTrue(writer.submit(dict(type='breakpoint', breakpointID='third')))
            self.assertFalse(writer.submit(dict(type='breakpoint', breakpointID='fourth')))
            self.assertFalse(writer.submit(dict(type='debugWarning', message='unavailable')))
            for key in ('first', 'second', 'third'):
                self.assertTrue(writer.submit(dict(type='breakpointEnd', breakpointID=key, message='done')))
        self.assertTrue(writer.drain(2))
        events = [json.loads(line) for line in writer.sink.getvalue().splitlines()]
        self.assertTrue(any(e['type'] == 'captureWarning' and '断点' in e['message'] for e in events))
        self.assertEqual([e['breakpointID'] for e in events if e['type'] == 'breakpointEnd'],
                         ['first', 'second', 'third'])
        self.assertFalse(writer.pending_ends)

    def test_continuous_overload_cannot_starve_control_delivery(self):
        class BusySink(io.StringIO):
            def write(self, line):
                if json.loads(line)['type'] == 'captureWarning' and self.tell() < 4096:
                    writer.submit(dict(type='response', value='x' * 2000))
                return super().write(line)

        writer = self.module.EventWriter(sink=BusySink(), maximum_bytes=8192)
        self.addCleanup(writer.close)
        with writer.condition:
            writer.submit(dict(type='response', value='x' * 2000))
            self.assertTrue(writer.submit(dict(type='breakpoint', breakpointID='active')))
            self.assertTrue(writer.submit(dict(type='breakpointEnd', breakpointID='active')))
        self.assertTrue(writer.drain(2))
        kinds = [json.loads(line)['type'] for line in writer.sink.getvalue().splitlines()]
        self.assertLessEqual(kinds.index('breakpoint'), 1)
        self.assertLessEqual(kinds.index('breakpointEnd'), 3)

    def test_identity_uses_one_prefix_and_global_budget_evicts_oldest(self):
        budget = self.module.BodyBudget(1024)
        first = self.module.BodyCollector("", budget=budget)
        first(b"a" * 700)
        self.assertIs(first.sample, first.raw_sample)
        second = self.module.BodyCollector("gzip", budget=budget)
        second(gzip.compress(b"b" * 700))
        self.assertLessEqual(budget.used, 1024)
        self.assertEqual(first.reason, "engine-body-budget")
        self.assertEqual(first.size, 700)
        self.assertEqual(len(first.sample), 0)
        first(b"more")
        self.assertEqual(first.size, 704)
        self.assertEqual(len(first.sample), 0)

    def test_terminal_snapshot_releases_collector_payload(self):
        flow = tflow.tflow()
        flow.request = http.Request.make("POST", "https://example.com/", b"", {"Content-Type":"text/plain"})
        self.addon.writer = self.module.EventWriter(sink=io.StringIO())
        self.addCleanup(self.addon.done)
        self.addon.requestheaders(flow)
        flow.request.stream(b"payload")
        self.addon.request(flow)
        flow.response = http.Response.make(200, b"", {"Content-Type":"text/plain"})
        self.addon.responseheaders(flow)
        flow.response.stream(b"reply")
        self.addon.response(flow)
        self.assertEqual(self.addon.body_budget.used, 0)
        self.assertEqual(len(flow.metadata["capture_request"].sample), 0)
        self.assertEqual(len(flow.metadata["capture_response"].sample), 0)
        self.assertTrue(self.addon.writer.drain(1))
        records = [json.loads(line) for line in self.addon.writer.sink.getvalue().splitlines()]
        self.assertEqual(records[-1]["flow"]["requestBody"]["text"], "payload")
        self.assertEqual(records[-1]["flow"]["responseBody"]["text"], "reply")

    def test_actual_target_controls_rules_despite_host_override(self):
        self.addon.settings.current = self.module.ProxySettings({"includes":[{"id":"i","location":"actual.example"}]})
        flow = tflow.tflow()
        flow.request = http.Request.make("GET", "https://actual.example/a")
        flow.request.headers["Host"] = "display.example:8443"
        result = CaptureTests.event(self, "requestheaders", flow)[0]["flow"]
        self.assertEqual(result["url"], "https://actual.example/a")
        self.assertEqual(result["host"], "actual.example")

    def test_slow_output_never_blocks_producer_and_reports_overflow(self):
        import threading
        import time
        class SlowSink:
            def __init__(self):
                self.release = threading.Event()
                self.lines = []
            def write(self, text):
                self.release.wait(2)
                self.lines.append(text)
            def flush(self):
                pass
        sink = SlowSink()
        writer = self.module.EventWriter(sink=sink, maximum_events=8, maximum_bytes=8192)
        start = time.monotonic()
        writer.submit({"type":"ready"})
        for index in range(1000):
            writer.submit({"type":"response", "flow":{"id":str(index), "body":"x" * 1000}})
        elapsed = time.monotonic() - start
        self.assertLess(elapsed, 0.5)
        self.assertLessEqual(writer.queued_bytes, 8192)
        self.assertLessEqual(writer.queued_events, 8)
        sink.release.set()
        self.assertTrue(writer.drain(2))
        writer.close()
        records = [json.loads(line) for line in "".join(sink.lines).splitlines()]
        self.assertTrue(any(row["type"] == "captureWarning" and row["droppedEvents"] > 0 for row in records))

    def test_breakpoint_lifecycle_survives_backlog_without_exceeding_the_queue_budget(self):
        import threading
        class Gate(io.StringIO):
            def __init__(self):
                super().__init__()
                self.entered = threading.Event()
                self.release = threading.Event()
            def write(self, value):
                self.entered.set()
                self.release.wait(3)
                return super().write(value)

        for limit, budget in [(8, 65536), (64, 16384)]:
            sink = Gate()
            writer = self.module.EventWriter(sink=sink, maximum_events=limit, maximum_bytes=budget)
            try:
                writer.submit(dict(type='ready'))
                self.assertTrue(sink.entered.wait(1))
                for i in range(100):
                    writer.submit(dict(type='request', flow=dict(id=str(i), body='x' * 50)))
                writer.submit(dict(type='breakpoint', breakpointID='b', flow=dict(id='pending')))
                writer.submit(dict(type='breakpointError', breakpointID='b', message='please retry'))
                for i in range(100):
                    writer.submit(dict(type='response', flow=dict(id=str(i))))
                writer.submit(dict(type='breakpointEnd', breakpointID='b', message='done'))
                for digest in ('old', 'new'):
                    writer.submit(dict(type='proxySettingsStatus', settingsDigest=digest))
                self.assertLessEqual(writer.queued_events, limit)
                self.assertLessEqual(writer.queued_bytes + writer.inflight_bytes, budget)
                sink.release.set()
                self.assertTrue(writer.drain(2))
                events = [json.loads(line) for line in sink.getvalue().splitlines()]
                self.assertEqual([e['type'] for e in events if e.get('breakpointID') == 'b'],
                                 ['breakpoint', 'breakpointError', 'breakpointEnd'])
                self.assertEqual([e['settingsDigest'] for e in events if e['type'] == 'proxySettingsStatus'], ['new'])
                self.assertTrue(any(e.get('droppedEvents', 0) > 0 for e in events))
            finally:
                sink.release.set()
                writer.close()

    def test_shared_budget_stays_bounded_across_many_collectors_and_raw_fallback(self):
        import gc
        budget = self.module.BodyBudget(65536)
        collectors = []
        peak = 0
        for index in range(200):
            collector = self.module.BodyCollector("gzip" if index % 2 else "", budget=budget)
            collectors.append(collector)
            wire = gzip.compress(b"x" * 16384) if index % 2 else b"x" * 16384
            collector(wire)
            peak = max(peak, budget.used)
            self.assertLessEqual(budget.used, 65536)
            self.assertEqual(budget.used, sum(item.retained for item in collectors))
        self.assertGreater(sum(item.reason == "engine-body-budget" for item in collectors), 190)
        invalid = self.module.BodyCollector("gzip", budget=budget)
        invalid(b"invalid")
        invalid(b" more")
        self.assertEqual(bytes(invalid.sample), b"invalid more")
        self.assertEqual(invalid.retained, len(invalid.sample))
        for item in collectors + [invalid]:
            item.release()
        self.assertEqual(budget.used, 0)
        self.assertEqual(len(budget.collectors), 0)
        temporary = self.module.BodyCollector("", budget=budget)
        temporary(b"disposable")
        del temporary
        gc.collect()
        self.assertEqual(budget.used, 0)

    def test_writer_coalesces_updates_prioritizes_terminals_and_freezes_snapshot(self):
        import threading
        class GateSink(io.StringIO):
            def __init__(self):
                super().__init__()
                self.entered = threading.Event()
                self.release = threading.Event()
            def write(self, value):
                self.entered.set()
                self.release.wait(2)
                return super().write(value)
        sink = GateSink()
        writer = self.module.EventWriter(sink=sink, maximum_events=3, maximum_bytes=65536)
        writer.submit({"type":"ready"})
        self.assertTrue(sink.entered.wait(1))
        writer.submit({"type":"request", "flow":{"id":"a"}})
        for index in range(100):
            writer.submit({"type":"update", "flow":{"id":"a", "version":index}})
        self.assertEqual(writer.queued_events, 2)
        writer.submit({"type":"response", "flow":{"id":"a", "version":100}})
        self.assertEqual(writer.queued_events, 2)
        sink.release.set()
        self.assertTrue(writer.drain(2))
        writer.close()
        events = [json.loads(line) for line in sink.getvalue().splitlines()]
        self.assertEqual([event["type"] for event in events], ["ready", "request", "response"])
        self.assertEqual(events[-1]["flow"]["version"], 100)


if __name__ == "__main__":
    unittest.main()
