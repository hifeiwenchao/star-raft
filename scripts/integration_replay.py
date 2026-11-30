"""Exercise the native replay transport through an isolated real mitmproxy."""
import http.server
import os
from pathlib import Path
import queue
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    observations = []
    def log_message(self, *args): pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        self.observations.append((self.path, body, self.headers.get_all('X-Repeat'), self.headers.get('X-Empty')))
        self.send_response(200); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_HEAD(self):
        self.observations.append((self.path, None, None, None))
        self.send_response(200); self.send_header('Content-Length', '99'); self.end_headers()
    def do_GET(self):
        self.observations.append((self.path, None, None, None))
        if self.path == '/slow': time.sleep(3)
        self.send_response(302 if self.path == '/redirect' else 200)
        if self.path == '/redirect': self.send_header('Location', '/unexpected-redirect')
        self.send_header('Content-Length', '2'); self.end_headers()
        try: self.wfile.write(b'OK')
        except (BrokenPipeError, ConnectionResetError): pass


def main():
    with tempfile.TemporaryDirectory(prefix='star-raft-replay-test-') as temporary:
        directory = Path(temporary)
        cert, key = directory/'upstream.pem', directory/'upstream.key'
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-keyout', str(key), '-out', str(cert), '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost,IP:127.0.0.1'], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        plain = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        secure = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); context.load_cert_chain(cert, key)
        secure.socket = context.wrap_socket(secure.socket, server_side=True)
        for server in (plain, secure): threading.Thread(target=server.serve_forever, daemon=True).start()
        with socket.socket() as listener: listener.bind(('127.0.0.1', 0)); port = listener.getsockname()[1]
        process = subprocess.Popen([str(Path(sys.executable).with_name('mitmdump')), '-q', '-s', str(ROOT/'engine/capture_addon.py'), '--listen-host', '127.0.0.1', '--listen-port', str(port), '--set', f'confdir={directory}/ca', '--set', f'ssl_verify_upstream_trusted_ca={cert}'], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=dict(os.environ, PYTHONDONTWRITEBYTECODE='1'))
        events = queue.Queue()
        def output():
            for line in process.stdout: events.put(line)
        threading.Thread(target=output, daemon=True).start()
        try:
            deadline = time.monotonic()+15
            while '"ready"' not in events.get(timeout=max(.1, deadline-time.monotonic())): pass
            executable = directory/'replay-harness'
            objects = list((ROOT/'.build/arm64-apple-macosx/debug/CaptureCore.build').glob('*.o'))
            subprocess.run(['swiftc', '-parse-as-library', '-I', str(ROOT/'.build/arm64-apple-macosx/debug/Modules'), *map(str, objects), str(ROOT/'Sources/BangCapture/ReplayClient.swift'), str(ROOT/'engine/tests/ReplayHarness.swift'), '-o', str(executable)], check=True)
            (directory/'.curlrc').write_text('location\nheader = "X-Unwanted-Config: active"\n')
            subprocess.run([str(executable), str(port), str(directory/'ca/mitmproxy-ca-cert.pem'), f'http://localhost:{plain.server_port}', f'https://localhost:{secure.server_port}'], check=True, timeout=30, env=dict(os.environ,CURL_HOME=str(directory)))
            posts = [row for row in Handler.observations if row[0].startswith('/echo')]
            assert posts == [('/echo?literal=%24%28unused%29', bytes([0,255,39,10,128]), ['first','second'], '')], posts
            assert not any(row[0]=='/unexpected-redirect' for row in Handler.observations)
            print('PASS actual upstream observed exact request bytes, duplicate/empty headers and no redirect')
        finally:
            process.terminate()
            try: process.wait(timeout=5)
            except subprocess.TimeoutExpired: process.kill(); process.wait()
            for server in (plain, secure): server.shutdown(); server.server_close()
            if process.returncode not in (0, -15): print(process.stderr.read())

if __name__ == '__main__': main()
