"""Real proxy debugging checks; temporary loopback services, no system proxy changes."""
from concurrent.futures import ThreadPoolExecutor
import base64
import http.client
import hashlib
import http.server
import json
import os
from pathlib import Path
import queue
import socket
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_GET(self):
        if self.path == '/ws':
            accept=base64.b64encode(hashlib.sha1((self.headers['Sec-WebSocket-Key']+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
            self.send_response(101); self.send_header('Upgrade','websocket'); self.send_header('Connection','Upgrade'); self.send_header('Sec-WebSocket-Accept',accept); self.end_headers()
            header=self.rfile.read(2); length=header[1]&127
            if length==126: length=int.from_bytes(self.rfile.read(2),'big')
            mask=self.rfile.read(4); body=self.rfile.read(length)
            body=bytes(value^mask[index%4] for index,value in enumerate(body))
            self.wfile.write(b'\x82\x7e'+len(body).to_bytes(2,'big')+body); self.wfile.flush()
            return
        body = b'x' * (17*1024*1024 if self.path == '/huge' else 32768 if self.path == '/large' else 1)
        self.send_response(200)
        self.send_header('Content-Length',str(len(body)))
        self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        body = self.rfile.read(int(self.headers['Content-Length']))
        self.send_response(200)
        if self.path.startswith('/rewrite'):
            payload = {'body': json.loads(body), 'path': self.path, 'header': self.headers['X-Debug']}
            body = json.dumps(payload).encode()
            self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers(); self.wfile.write(body)


def main():
    with tempfile.TemporaryDirectory(prefix='star-raft-debug-') as temporary:
        directory = Path(temporary); settings = directory/'settings.json'; commands = directory/'commands'; commands.mkdir(mode=0o700)
        local = directory/'local.png'; local.write_bytes(b'\x89PNG\x00\xff')
        server = http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
        threading.Thread(target=server.serve_forever,daemon=True).start()
        with socket.socket() as sock:
            sock.bind(('127.0.0.1',0)); port=sock.getsockname()[1]
        upstream = f'http://127.0.0.1:{server.server_port}'
        rewrite_location = upstream + '/rewrite'
        def rewrite(stage, target, key, value):
            return {'id': stage + key, 'location': rewrite_location, 'stage': stage, 'target': target,
                    'key': key, 'action': 'set', 'value': value}
        rewrites = [rewrite('request', 'query', 'page', '2'),
                    rewrite('request', 'header', 'X-Debug', 'test'),
                    rewrite('request', 'json', '/name', '"modified"'),
                    rewrite('response', 'json', '/result', 'false')]
        settings.write_text(json.dumps({'rewrites': rewrites, 'localMappings':[{'id':'local','fromURL':'http://local.invalid/*','filePath':str(local)}],
            'breakpoints':[{'id':'break','location':upstream+'/edit','onRequest':True,'onResponse':True}],
            'throttle':{'enabled':True,'latencyMilliseconds':100,'uploadBytesPerSecond':32768,'downloadBytesPerSecond':32768}}))
        env=dict(os.environ,STAR_RAFT_PROXY_SETTINGS=str(settings),STAR_RAFT_COMMAND_DIRECTORY=str(commands))
        executable=Path(os.environ['CONDA_PREFIX'])/'bin/mitmdump'
        process=subprocess.Popen([str(executable),'-q','-s',str(ROOT/'engine/capture_addon.py'),'--listen-host','127.0.0.1','--listen-port',str(port),'--set',f'confdir={directory}/ca'],env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        events=queue.Queue(); errors=[]
        def output():
            for line in process.stdout:
                try: events.put(json.loads(line))
                except ValueError: pass
        threading.Thread(target=output,daemon=True).start()
        threading.Thread(target=lambda:errors.extend(process.stderr),daemon=True).start()
        def fetch(path,method='GET',body=None,headers=None):
            connection=http.client.HTTPConnection('127.0.0.1',port,timeout=15)
            started=time.monotonic()
            connection.request(method,path,body=body,headers=headers or {})
            response=connection.getresponse(); content=response.read(); connection.close()
            return response.status,content,time.monotonic()-started
        def websocket_echo():
            with socket.create_connection(('127.0.0.1',port),timeout=15) as sock:
                sock.sendall((f'GET {upstream}/ws HTTP/1.1\r\nHost: 127.0.0.1:{server.server_port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: AAAAAAAAAAAAAAAAAAAAAA==\r\n\r\n').encode())
                reader=sock.makefile('rb')
                assert b'101' in reader.readline()
                while reader.readline()!=b'\r\n': pass
                started=time.monotonic(); body=b'w'*32768; mask=b'abcd'
                masked=bytes(value^mask[index%4] for index,value in enumerate(body))
                sock.sendall(b'\x82\xfe'+len(body).to_bytes(2,'big')+mask+masked)
                assert reader.read(2)==b'\x82\x7e'
                length=int.from_bytes(reader.read(2),'big'); received=reader.read(length)
                assert received==body
                elapsed=time.monotonic()-started
                assert elapsed>=1.8,elapsed
                return elapsed
        def wait(kind,timeout=10):
            end=time.monotonic()+timeout
            while time.monotonic()<end:
                event=events.get(timeout=max(.1,end-time.monotonic()))
                if event.get('type')==kind:return event
            raise AssertionError('Missing '+kind)
        try:
            wait('ready')
            status,content,_=fetch('http://local.invalid/image')
            assert status==200 and content==local.read_bytes(),(status,content,errors)
            status, content, _ = fetch(upstream + '/rewrite?page=1', 'POST', b'{"name":"original"}',
                                       {'Content-Type': 'application/json'})
            assert status == 200 and json.loads(content) == {
                'body': {'name': 'modified'}, 'path': '/rewrite?page=2', 'header': 'test', 'result': False
            }, (status, content, errors)
            with ThreadPoolExecutor(3) as pool:
                editing=pool.submit(fetch,upstream+'/edit','POST',b'old')
                for stage in ('request','response'):
                    event=wait('breakpoint'); assert event['breakpointStage']==stage,event
                    edit={'bodyBase64':base64.b64encode(b'edited-'+stage.encode()).decode()}
                    if stage=='response':edit['statusCode']=201
                    pending=commands/'pending.tmp'; pending.write_text(json.dumps({'action':'continue',stage:edit})); pending.rename(commands/(event['breakpointID']+'.json'))
                assert editing.result()[:2]==(201,b'edited-response')
                large=pool.submit(fetch,upstream+'/large')
                small=pool.submit(fetch,upstream+'/small')
                small_result=small.result(); large_result=large.result()
                assert large_result[0]==200 and len(large_result[1])==32768
                assert large_result[2]>=.9,large_result[2]
                assert small_result[2]<large_result[2]-.4,(small_result[2],large_result[2])
                uploaded=fetch(upstream+'/upload','POST',b'u'*32768)
                assert uploaded[:2]==(200,b'u'*32768)
                assert uploaded[2]>=1.8,uploaded[2]
            ws_seconds=websocket_echo()
            updated=json.loads(settings.read_text()); updated['throttle']['enabled']=False
            pending_settings=directory/'settings.tmp'; pending_settings.write_text(json.dumps(updated)); pending_settings.replace(settings)
            # requestheaders loads the new settings; allow the upload reader to
            # consume its first small HTTP header under the old rate.
            huge=fetch(upstream+'/huge')
            assert huge[0]==200 and len(huge[1])==17*1024*1024
            print(json.dumps({'WebSocket32768EchoSeconds':round(ws_seconds,3),'largeStreaming':'17MiB passed','MapLocal' :'passed', 'Rewrite': 'passed','breakpointEdits':'passed','concurrentSmallSeconds':round(small_result[2],3),'download32768Seconds':round(large_result[2],3),'uploadAndEcho32768Seconds':round(uploaded[2],3)}))
        finally:
            process.terminate()
            try:process.wait(timeout=5)
            except subprocess.TimeoutExpired:process.kill();process.wait()
            server.shutdown()
            if process.returncode not in (0,-15): print(''.join(errors))

if __name__=='__main__':main()
