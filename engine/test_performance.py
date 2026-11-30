"""Regressions for forwarding-loop stalls and completed breakpoint bookkeeping."""
import asyncio
import gc
import inspect
import threading
import time
import unittest
import weakref
from unittest.mock import patch

from mitmproxy import http
from mitmproxy.test import tflow
from test_debug_features import addon_module, Writer


class EnginePerformanceTests(unittest.IsolatedAsyncioTestCase):
    async def test_map_local_file_io_does_not_block_other_connections(self):
        addon = addon_module.CaptureAddon(Writer())
        addon.settings.current = addon_module.ProxySettings({"localMappings": [
            {"id": "l", "fromURL": "https://example.com/*", "filePath": "/tmp/local"}]})
        flow = tflow.tflow()
        flow.request = http.Request.make("GET", "https://example.com/a")
        loop_thread = threading.get_ident()
        io_threads = []
        heartbeat = []

        def slow_response(mapping, method):
            io_threads.append(threading.get_ident())
            time.sleep(.12)  # A slow filesystem read, without depending on disk cache.
            return http.Response.make(200, b"local")

        async def handle():
            result = addon.requestheaders(flow)
            if inspect.isawaitable(result):
                await result

        async def other_connection():
            await asyncio.sleep(.02)
            heartbeat.append(time.monotonic())

        with patch.object(addon_module.LocalMapping, "response", slow_response):
            start = time.monotonic()
            await asyncio.gather(handle(), other_connection())
        lag = heartbeat[0] - start
        print(f"Map Local concurrent connection delay: {lag * 1000:.1f} ms")
        self.assertLess(lag, .09)
        self.assertNotEqual(io_threads[0], loop_thread)
        self.assertEqual(flow.response.content, b"local")
        self.assertTrue(flow.metadata["capture_local"])

    async def test_completed_breakpoints_do_not_keep_registered_finalizers(self):
        gc.collect()
        baseline = len(weakref.finalize._registry)
        addon = addon_module.CaptureAddon(Writer())
        addon.settings.current = addon_module.ProxySettings({"breakpoints": [
            {"id": "b", "location": "example.com"}]})
        flows = []
        for _ in range(200):
            flow = tflow.tflow()
            flow.request = http.Request.make("GET", "https://example.com/")
            addon.requestheaders(flow)
            addon._request_complete(flow)
            flows.append(flow)  # mitmproxy may retain completed flows for its session.
        extra = len(weakref.finalize._registry) - baseline
        print(f"Finalizers retained for 200 completed breakpoint stages: {extra}")
        self.assertEqual(extra, 0)
        self.assertFalse(addon.breakpoint_buffers)

    async def test_abandoned_breakpoint_flow_releases_buffer_slot(self):
        addon = addon_module.CaptureAddon(Writer())
        addon.settings.current = addon_module.ProxySettings({"breakpoints": [
            {"id": "b", "location": "example.com"}]})
        flow = tflow.tflow()
        flow.request = http.Request.make("GET", "https://example.com/")
        addon.requestheaders(flow)
        self.assertEqual(len(addon.breakpoint_buffers), 1)
        del flow
        gc.collect()
        self.assertFalse(addon.breakpoint_buffers)

    async def test_response_error_and_shutdown_remove_breakpoint_cleanup(self):
        for finish in ("response", "error", "done"):
            with self.subTest(finish=finish):
                addon = addon_module.CaptureAddon(Writer())
                addon.settings.current = addon_module.ProxySettings({"breakpoints": [
                    {"id": "b", "location": "example.com", "onRequest": False,
                     "onResponse": True}]})
                flow = tflow.tflow(resp=True)
                flow.request = http.Request.make("GET", "https://example.com/")
                addon.requestheaders(flow)
                addon.responseheaders(flow)
                finalizer = addon._breakpoint_finalizers[(flow.id, "response")]
                if finish == "response":
                    await addon.response(flow)
                elif finish == "error":
                    addon.error(flow)
                else:
                    addon.done()
                self.assertFalse(finalizer.alive)
                self.assertFalse(addon.breakpoint_buffers)
