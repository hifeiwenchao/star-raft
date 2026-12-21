import asyncio
import base64
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from mitmproxy import http
from mitmproxy.test import tflow

spec = importlib.util.spec_from_file_location('debug_addon', Path(__file__).with_name('capture_addon.py'))
addon_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(addon_module)

class Writer:
    def __init__(self): self.events = []
    def submit(self, event): self.events.append(event)
    def close(self): pass

class DebugTests(unittest.IsolatedAsyncioTestCase):
    async def test_rejected_command_can_retry_or_auto_continue_if_feedback_is_lost(self):
        for reject_feedback in (False, True):
            addon, writer = self.make({'breakpoints': [{'id': 'b', 'location': 'example.test'}]})
            if reject_feedback:
                send = writer.submit
                writer.submit = lambda event: False if event['type'] == 'breakpointError' else send(event)
            with tempfile.TemporaryDirectory() as folder:
                addon.command_directory = Path(folder)
                flow = tflow.tflow()
                flow.request = http.Request.make('POST', 'https://example.test/', b'original')
                addon.requestheaders(flow)
                task = asyncio.create_task(addon.request(flow))
                await asyncio.sleep(0)
                breakpoint = next(e for e in writer.events if e['type'] == 'breakpoint')
                path = Path(folder) / (breakpoint['breakpointID'] + '.json')
                path.write_text('{"action":"invalid"}')
                if not reject_feedback:
                    for _ in range(100):
                        if not path.exists():
                            break
                        await asyncio.sleep(.01)
                    self.assertTrue(any(e['type'] == 'breakpointError' for e in writer.events))
                    path.write_text('{"action":"continue","request":{"method":"PUT"}}')
                await asyncio.wait_for(task, timeout=1)
                self.assertFalse(addon.pending_breakpoints)
                self.assertFalse(path.exists())
                self.assertEqual(flow.request.method, 'POST' if reject_feedback else 'PUT')
                self.assertEqual(flow.request.raw_content, b'original')
                ends = [e for e in writer.events if e['type'] == 'breakpointEnd']
                self.assertEqual(len(ends), 1)
                self.assertEqual('自动继续' in ends[0]['message'], reject_feedback)

    async def test_output_failure_while_sending_breakpoint_ends_wait(self):
        class BrokenPipe(io.StringIO):
            def write(self, line):
                if json.loads(line)['type'] == 'breakpoint':
                    raise BrokenPipeError
                return super().write(line)

        writer = addon_module.EventWriter(sink=BrokenPipe())
        self.addCleanup(writer.close)
        capture = addon_module.CaptureAddon(writer=writer)
        capture.settings.current = addon_module.ProxySettings({'breakpoints': [{'id': 'b', 'location': 'example.test'}]})
        with tempfile.TemporaryDirectory() as folder:
            capture.command_directory = Path(folder)
            flow = tflow.tflow()
            flow.request = http.Request.make('POST', 'https://example.test/', b'payload')
            capture.requestheaders(flow)
            await asyncio.wait_for(capture.request(flow), timeout=1)
            self.assertTrue(writer.closed)
            self.assertFalse(writer.pending_ends)
            self.assertFalse(capture.pending_breakpoints)
            self.assertFalse(capture.breakpoint_buffers)
            self.assertEqual(flow.request.raw_content, b'payload')

    async def test_interrupted_buffered_upload_remains_incomplete_without_framing_header(self):
        addon, writer = self.make({'breakpoints': [{'id': 'b', 'location': 'example.test', 'onRequest': True}]})
        flow = tflow.tflow(err=True)
        flow.request = http.Request.make('POST', 'https://example.test/upload', b'')
        flow.request.headers.pop('Content-Length', None)
        flow.request.raw_content = None
        addon.requestheaders(flow)
        addon.error(flow)
        body = writer.events[-1]['flow']['requestBody']
        self.assertIsNotNone(body)
        self.assertTrue(body['truncated'])
        self.assertEqual(body['truncationReason'], 'interruptedBody')
        self.assertFalse(addon.breakpoint_buffers)

    async def test_unqueueable_breakpoint_fails_open_without_waiting_for_user(self):
        writer = addon_module.EventWriter(sink=io.StringIO(), maximum_bytes=4096)
        self.addCleanup(writer.close)
        capture = addon_module.CaptureAddon(writer=writer)
        capture.settings.current = addon_module.ProxySettings({'breakpoints': [{'id':'b','location':'example.test'}]})
        with tempfile.TemporaryDirectory() as folder:
            capture.command_directory = Path(folder)
            flow = tflow.tflow()
            flow.request = http.Request.make('POST', 'https://example.test/', b'x' * 8192)
            capture.requestheaders(flow)
            task = asyncio.create_task(capture.request(flow))
            try:
                done, _ = await asyncio.wait({task}, timeout=0.25)
                self.assertIn(task, done, 'a breakpoint the UI never received must not stall forwarding')
                await task
                self.assertFalse(capture.pending_breakpoints)
                self.assertFalse(capture.breakpoint_buffers)
                self.assertFalse(flow.metadata.get('capture_paused'))
                self.assertEqual(flow.request.raw_content, b'x' * 8192)
                self.assertTrue(writer.drain(1))
                events = [json.loads(line) for line in writer.sink.getvalue().splitlines()]
                self.assertFalse(any(e['type'].startswith('breakpoint') for e in events))
                self.assertTrue(any(e['type'] == 'debugWarning' for e in events))
            finally:
                if not task.done():
                    task.cancel()
                    await asyncio.gather(task, return_exceptions=True)

    async def test_buffered_upload_headers_are_not_an_empty_request_body(self):
        addon, writer = self.make({'breakpoints': [{'id': 'b', 'location': 'example.test', 'onRequest': True}]})
        flow = tflow.tflow()
        flow.request = http.Request.make('POST', 'https://example.test/upload', b'payload')
        flow.request.raw_content = None
        addon.requestheaders(flow)
        snapshot = writer.events[-1]['flow']
        self.assertIsNotNone(snapshot['requestBody'])
        self.assertTrue(snapshot['requestBody']['truncated'])
        flow.request.raw_content = b'payload'
        addon._request_complete(flow)
        self.assertFalse(writer.events[-1]['flow']['requestBody']['truncated'])

    def make(self, value):
        writer = Writer()
        addon = addon_module.CaptureAddon(writer)
        addon.settings.current = addon_module.ProxySettings(value)
        return addon, writer

    async def test_local_binary_and_failure_never_fall_back(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'image.png'
            path.write_bytes(b'\x89PNG\0\xff')
            addon, _ = self.make({'localMappings':[{'id':'l','fromURL':'https://example.com/*','filePath':str(path)}]})
            flow = tflow.tflow(); flow.request = http.Request.make('GET','https://example.com/a')
            await addon.requestheaders(flow)
            self.assertEqual(flow.response.content, path.read_bytes())
            self.assertEqual(flow.response.headers['Content-Type'], 'image/png')
            path.unlink()
            flow = tflow.tflow(); flow.request = http.Request.make('GET','https://example.com/a')
            await addon.requestheaders(flow)
            self.assertEqual(flow.response.status_code, 502)

    async def test_request_and_response_edit_command(self):
        addon, writer = self.make({'breakpoints':[{'id':'r','location':'example.com','onRequest':True,'onResponse':True}]})
        with tempfile.TemporaryDirectory() as directory:
            addon.command_directory = Path(directory)
            flow = tflow.tflow(); flow.request = http.Request.make('POST','https://example.com/a',b'old')
            addon.requestheaders(flow)
            self.assertFalse(flow.request.stream)
            for stage in ('request','response'):
                if stage == 'response':
                    flow.response = http.Response.make(200,b'old'); addon.responseheaders(flow)
                task = asyncio.create_task(getattr(addon, stage)(flow))
                await asyncio.sleep(.02)
                event = next(e for e in reversed(writer.events) if e['type']=='breakpoint')
                self.assertEqual(event['breakpointStage'],stage)
                command = {'action':'continue', stage: {'bodyBase64':base64.b64encode(b'new').decode(), 'headers':[{'name':'X-Test','value':'yes'}]}}
                if stage == 'request': command[stage].update(method='PUT',url='https://example.com/edited')
                else: command[stage]['statusCode']=201
                (Path(directory)/(event['breakpointID']+'.json')).write_text(json.dumps(command))
                await task
                message = getattr(flow,stage)
                self.assertEqual(message.content,b'new')
                self.assertEqual(message.headers['X-Test'],'yes')
            self.assertEqual(flow.request.method,'PUT'); self.assertEqual(flow.response.status_code,201)

    async def test_validation_and_defaults(self):
        self.assertFalse(addon_module.ProxySettings({}).throttle['enabled'])
        for value in ({'throttle':{'enabled':True,'uploadBytesPerSecond':-1}}, {'localMappings':[{'id':'x','fromURL':'https://example.com/*','filePath':'/x','statusCode':99}]}, {'breakpoints':[{'id':'x','location':'example.com','onRequest':'yes'}]}):
            with self.assertRaises(ValueError): addon_module.ProxySettings(value)

    async def test_pacing_yields_event_loop(self):
        class Reader:
            async def read(self,n): return b'x'*100
        reader = addon_module.PacedReader(Reader(), lambda:1000)
        task = asyncio.create_task(reader.read(100))
        await asyncio.sleep(.02)
        self.assertFalse(task.done())
        self.assertEqual(await task,b'x'*100)

    async def test_local_precedence_head_and_empty_status(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)/'x'; path.write_bytes(b'local')
            value = {'mappingEnabled':True,'mappings':[{'id':'r','fromURL':'https://example.com/*','toURL':'http://unreachable.invalid/'}],
                     'localMappings':[{'id':'l','fromURL':'https://example.com/*','filePath':str(path)}]}
            addon,_=self.make(value)
            flow=tflow.tflow(); flow.request=http.Request.make('HEAD','https://example.com/a')
            await addon.requestheaders(flow)
            self.assertEqual(flow.request.url,'https://example.com/a')
            self.assertEqual(flow.response.raw_content,b'')
            self.assertEqual(flow.response.headers['Content-Length'],'5')
            value['localMappings'][0]['statusCode']=204
            addon,_=self.make(value)
            flow=tflow.tflow(); flow.request=http.Request.make('GET','https://example.com/a')
            await addon.requestheaders(flow)
            self.assertEqual(flow.response.raw_content,b'')

    async def test_breakpoint_timeout_and_invalid_edit_are_safe(self):
        addon,writer=self.make({'breakpoints':[{'id':'r','location':'example.com','onRequest':True}]})
        with tempfile.TemporaryDirectory() as directory:
            addon.command_directory=Path(directory); addon.breakpoint_timeout=.08
            flow=tflow.tflow(); flow.request=http.Request.make('GET','https://example.com/a')
            addon.requestheaders(flow)
            task=asyncio.create_task(addon.request(flow)); await asyncio.sleep(.01)
            event=next(e for e in writer.events if e['type']=='breakpoint')
            (Path(directory)/(event['breakpointID']+'.json')).write_text(json.dumps({'action':'continue','request':{'method':'PUT','headers':[{'name':'X-Invalid','value':'bad\r\nheader'}]}}))
            await task
            self.assertEqual(flow.request.method,'GET')
            self.assertFalse(addon.pending_breakpoints)
            self.assertTrue(any(e['type']=='breakpointEnd' for e in writer.events))

    async def test_invalid_breakpoint_and_content_type(self):
        for value in ({'breakpoints':[{'id':'b','location':'example.com','onRequest':False,'onResponse':False}]},
                      {'breakpoints':[{'id':'b','location':'example.com/?q=x'}]},
                      {'localMappings':[{'id':'l','fromURL':'https://example.com','filePath':'/tmp/f','contentType':'中文'}]}):
            with self.assertRaises(ValueError): addon_module.ProxySettings(value)

    async def test_unsupported_mitmproxy_version_reports_unavailable(self):
        from unittest.mock import patch
        from mitmproxy import version
        addon,writer=self.make({})
        with patch.object(version,'VERSION','99.0.0'):
            addon._install_pacing()
        self.assertIsNone(addon._original_handle_connection)
        self.assertTrue(any(e['type']=='debugWarning' and '12.3.1' in e['message'] for e in writer.events))

    async def test_buffer_slots_bound_before_body_and_release(self):
        addon,writer=self.make({'breakpoints':[{'id':'b','location':'example.com'}]})
        flows=[]
        for _ in range(33):
            flow=tflow.tflow(); flow.request=http.Request.make('POST','https://example.com/a')
            addon.requestheaders(flow); flows.append(flow)
        self.assertEqual(len(addon.breakpoint_buffers),32)
        self.assertFalse(flows[-1].metadata['capture_break_request'])
        self.assertTrue(callable(flows[-1].request.stream))
        addon.error(flows[0]); self.assertEqual(len(addon.breakpoint_buffers),31)

    async def test_command_stage_headers_and_no_body_response_safety(self):
        flow=tflow.tflow(resp=True)
        for command in ({'action':'continue','request':{},'response':{}}, {'action':'abort','request':{}},
                        {'action':'continue','request':{'headers':[{'name':'bad(name','value':'x'}]}},
                        {'action':'continue','request':{'headers':[{'name':'x','value':'\x01'}]}}):
            with self.assertRaises(ValueError): addon_module.CaptureAddon._apply_command(flow,'request',command)
        addon_module.CaptureAddon._apply_command(flow,'response',{'action':'continue','response':{'statusCode':204,'bodyBase64':'eA=='}})
        self.assertEqual(flow.response.raw_content,b'')
        self.assertNotIn('content-length',flow.response.headers)

    async def test_concrete_url_literal_star_and_explicit_virtual_host(self):
        flow=tflow.tflow(); flow.request=http.Request.make('GET','https://example.com/a')
        addon_module.CaptureAddon._apply_command(flow,'request',{'action':'continue','request':{'url':'https://target.example/path*?q=*','headers':[{'name':'Host','value':'virtual.example'}]}})
        self.assertEqual(flow.request.url,'https://target.example/path*?q=*')
        self.assertEqual(flow.request.host_header,'virtual.example')
        addon_module.CaptureAddon._apply_command(flow,'request',{'action':'continue','request':{'url':'https://next.example:8443/a'}})
        self.assertEqual(flow.request.host_header,'next.example:8443')
        for url in ('http://example.com:0/a','http://u:p@example.com/a','https://example.com/a#f','https://example.com/a b','https://example.com/'+('a'*16384),'https://example.com/中文'):
            with self.assertRaises(ValueError): addon_module.CaptureAddon._apply_command(flow,'request',{'action':'continue','request':{'url':url}})

    async def test_buffer_bound_installed_for_unsupported_version(self):
        from unittest.mock import patch, MagicMock
        from mitmproxy import ctx,version
        addon,_=self.make({})
        options=MagicMock()
        with patch.object(version,'VERSION','99.0.0'), patch.object(ctx,'options',options,create=True):
            addon._install_pacing()
        options.update.assert_called_once_with(stream_large_bodies='1m')
