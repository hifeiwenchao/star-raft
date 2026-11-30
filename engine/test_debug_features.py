import asyncio
import base64
import importlib.util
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
