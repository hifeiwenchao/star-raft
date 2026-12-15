import gzip
import json
import unittest

from mitmproxy import http
from mitmproxy.test import tflow
from test_debug_features import Writer, addon_module


def rule(target, key, value="", stage="request", action="set", location="example.com"):
    return dict(id=key, enabled=True, target=target, key=key, value=value, stage=stage,
                action=action, location=location)


class RewriteTests(unittest.TestCase):
    def make(self, rules):
        writer = Writer()
        addon = addon_module.CaptureAddon(writer)
        addon.settings.current = addon_module.ProxySettings({"rewrites": rules})
        return addon, writer

    def test_headers_query_and_compressed_response_match_original_url(self):
        addon, writer = self.make([
            rule("query", "v", "new"), rule("query", "delete", action="remove"),
            rule("header", "X-Test", "added"), rule("header", "X-Remove", action="remove"),
            rule("json", "/x~1y/0/name", '"new"', stage="response"),
            rule("json", "/x~1y/0/old", action="remove", stage="response")
        ])
        flow = tflow.tflow()
        flow.request = http.Request.make("GET", "https://example.com/?v=1&v=2&delete=x&keep=y",
                                         headers={"X-Remove": "old"})
        addon.requestheaders(flow)
        self.assertEqual(dict(flow.request.query), {"v": "new", "keep": "y"})
        self.assertEqual(flow.request.headers["X-Test"], "added")
        self.assertNotIn("X-Remove", flow.request.headers)
        flow.response = http.Response.make(200, b'{"x/y":[{"name":"old","old":false}]}',
                                           {"Content-Type": "application/problem+json", "ETag": "old"})
        flow.response.encode("gzip")
        addon.responseheaders(flow)
        self.assertFalse(flow.response.stream)
        addon.response(flow)
        self.assertEqual(json.loads(gzip.decompress(flow.response.raw_content)), {"x/y": [{"name": "new"}]})
        self.assertIn("rewrite", writer.events[-1]["flow"]["ruleHits"])
        self.assertEqual(flow.response.headers["Content-Length"], str(len(flow.response.raw_content)))
        self.assertNotIn("ETag", flow.response.headers)
        self.assertFalse(any(event["type"] == "debugWarning" for event in writer.events))

    def test_config_switch_during_flow_keeps_original_response_rule(self):
        addon, _ = self.make([rule("json", "/status", '"first"', stage="response")])
        flow = tflow.tflow()
        flow.request = http.Request.make("GET", "https://example.com/")
        addon.requestheaders(flow)
        addon.settings.current = addon_module.ProxySettings({})
        flow.response = http.Response.make(200, b'{}', {"Content-Type": "application/json"})
        addon.responseheaders(flow)
        addon.response(flow)
        self.assertEqual(json.loads(flow.response.content), {"status": "first"})

    def test_malformed_or_large_decoded_json_preserves_original(self):
        for body in (b'broken', b'{"test":"' + b'x' * (1024 * 1024) + b'"}'):
            addon, writer = self.make([rule("json", "/test", "true")])
            flow = tflow.tflow()
            flow.request = http.Request.make("POST", "https://example.com/", body,
                                             {"Content-Type": "application/json"})
            flow.request.encode("gzip")
            original = flow.request.raw_content
            addon.requestheaders(flow)
            addon.request(flow)
            self.assertEqual(flow.request.raw_content, original)
            self.assertTrue(any(event["type"] == "debugWarning" for event in writer.events))

    def test_unmatched_and_certificate_hosts_remain_untouched(self):
        addon, _ = self.make([rule("header", "X-Test", "added"),
                              rule("header", "X-Cert", "added", location="mitm.it")])
        for host in ("other.example", "mitm.it"):
            flow = tflow.tflow()
            flow.request = http.Request.make("GET", "http://" + host + "/")
            addon.requestheaders(flow)
            self.assertNotIn("X-Test", flow.request.headers)
            self.assertNotIn("X-Cert", flow.request.headers)

    def test_large_declared_body_uses_standard_streaming(self):
        addon, writer = self.make([rule("json", "/name", '"changed"')])
        flow = tflow.tflow()
        flow.request = http.Request.make("POST", "https://example.com/", b"{}",
                                         {"Content-Type": "application/json"})
        flow.request.headers["content-length"] = str(2 * 1024 * 1024)
        addon.requestheaders(flow)
        self.assertTrue(callable(flow.request.stream))
        self.assertFalse(addon.breakpoint_buffers)
        self.assertTrue(any(event["type"] == "debugWarning" for event in writer.events))
