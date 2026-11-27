"""Run with the star-raft Conda Python. No changes to system trust or proxies."""
import datetime
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import gzip
import http.client
import http.server
import json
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

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import NameOID

ROOT = Path(__file__).resolve().parents[1]


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == "/events":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"data: hello\n\n")
            self.wfile.flush()
            # The test releases this only after observing status and streamed body.
            self.server.release_sse.wait(timeout=15)
            return
        payload = (b"hello-stream " * 220000) if self.path == "/large" else '{"message":"星舟 HTTPS"}'.encode()
        wire = gzip.compress(payload)
        self.send_response(200)
        self.send_header("Content-Type", "application/json; charset=utf-8" if self.path != "/large" else "text/plain")
        self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Length", str(len(wire)))
        self.end_headers()
        self.wfile.write(wire)

    def do_POST(self):
        payload = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path.startswith("/mapped/"):
            payload = json.dumps({"path": self.path, "host": self.headers.get("Host"),
                "marker": self.headers.get("X-Marker"), "body": payload.decode()}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


def main():
    with tempfile.TemporaryDirectory(prefix="star-raft-integration-") as scratch:
        scratch = Path(scratch)
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "localhost")])
        now = datetime.datetime.now(datetime.timezone.utc)
        cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
                .serial_number(x509.random_serial_number()).not_valid_before(now - datetime.timedelta(minutes=1))
                .not_valid_after(now + datetime.timedelta(days=1))
                .add_extension(x509.SubjectAlternativeName([x509.DNSName("localhost")]), False)
                .add_extension(x509.BasicConstraints(ca=True, path_length=None), True).sign(key, hashes.SHA256()))
        certificate, private_key = scratch / "server.pem", scratch / "key.pem"
        certificate.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
        private_key.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        httpd.release_sse = threading.Event()
        httpsd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(certificate, private_key)
        httpsd.socket = context.wrap_socket(httpsd.socket, server_side=True)
        for server in (httpd, httpsd):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        proxy_port = free_port()
        executable = Path(sys.executable).with_name("mitmdump")
        command = [str(executable), "-q", "--set", "flow_detail=0", "--listen-host", "127.0.0.1", "--listen-port", str(proxy_port),
                   "--set", f"confdir={scratch / 'ca'}", "--set", f"ssl_verify_upstream_trusted_ca={certificate}",
                   "-s", str(ROOT / "engine/capture_addon.py")]
        events = queue.Queue()
        settings_path = scratch / "proxy-settings.json"
        settings_path.write_text("{}")
        environment = dict(os.environ, STAR_RAFT_PROXY_SETTINGS=str(settings_path))
        with (scratch / "stderr").open("w+") as errors:
            child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=errors, text=True, env=environment)
            def collect():
                for line in child.stdout:
                    events.put(json.loads(line))
            threading.Thread(target=collect, daemon=True).start()
            try:
                assert events.get(timeout=15)["type"] == "ready"
                for scheme, server, path in [("http", httpd, "/json"), ("https", httpsd, "/json"), ("https", httpsd, "/large")]:
                    url = f"{scheme}://localhost:{server.server_port}{path}"
                    result = subprocess.run(["curl", "--silent", "--show-error", "--fail", "--compressed", "--noproxy", "", "--proxy", f"http://127.0.0.1:{proxy_port}", "--cacert", str(scratch / "ca/mitmproxy-ca-cert.pem"), url], capture_output=True, timeout=15)
                    assert result.returncode == 0, result.stderr
                    response = None
                    deadline = time.monotonic() + 10
                    while time.monotonic() < deadline:
                        event = events.get(timeout=10)
                        if event["type"] == "response" and event["flow"]["url"] == url:
                            response = event["flow"]
                            break
                    assert response and response["statusCode"] == 200
                    body = response["responseBody"]
                    assert body["byteCount"] == len(result.stdout), (body, len(result.stdout))
                    assert body["truncated"] == (path == "/large")
                    assert body["text"] == result.stdout[:1048576].decode()
                    print(f"PASS {scheme.upper()} {path}: decoded {body['byteCount']} bytes, truncated={body['truncated']}")
                upload_url = f"http://localhost:{httpd.server_port}/upload"
                with socket.create_connection(("127.0.0.1", proxy_port), timeout=10) as client:
                    client.sendall((f"POST {upload_url} HTTP/1.1\r\nHost: localhost:{httpd.server_port}\r\nContent-Length: 11\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n").encode())
                    while True:
                        event = events.get(timeout=10)
                        if event["type"] == "request" and event["flow"]["url"] == upload_url:
                            break
                    assert event["flow"]["requestBody"]["byteCount"] == 0
                    assert event["flow"]["requestBody"]["truncationReason"] == "streamInProgress"
                    client.sendall(b"hello world")
                    while client.recv(65536):
                        pass
                    while True:
                        event = events.get(timeout=10)
                        if (event["type"] == "update" and event["flow"]["url"] == upload_url
                                and not event["flow"]["requestBody"]["truncated"]):
                            break
                    assert event["flow"]["requestBody"]["text"] == "hello world"
                print("PASS slow upload: request visible before body, complete body delivered as update")
                sse_url = f"http://localhost:{httpd.server_port}/events"
                with socket.create_connection(("127.0.0.1", proxy_port), timeout=10) as client:
                    client.sendall((f"GET {sse_url} HTTP/1.1\r\nHost: localhost:{httpd.server_port}\r\nConnection: close\r\n\r\n").encode())
                    saw_headers = False
                    deadline = time.monotonic() + 10
                    while time.monotonic() < deadline:
                        event = events.get(timeout=max(0.1, deadline - time.monotonic()))
                        flow = event.get("flow", {})
                        if flow.get("url") != sse_url:
                            continue
                        assert event["type"] != "response", "SSE must remain open until progress is visible"
                        if flow.get("statusCode") == 200:
                            saw_headers = True
                        body = flow.get("responseBody")
                        if body and body.get("text") == "data: hello\n\n":
                            assert saw_headers and flow["endedAt"] is None
                            assert body["truncated"] and body["truncationReason"] == "streamInProgress"
                            break
                    else:
                        raise AssertionError("SSE progress was not visible before EOF")
                    httpd.release_sse.set()
                    while client.recv(65536):
                        pass
                    while True:
                        event = events.get(timeout=10)
                        if event["type"] == "response" and event["flow"]["url"] == sse_url:
                            break
                    assert event["flow"]["responseBody"]["text"] == "data: hello\n\n"
                    assert not event["flow"]["responseBody"]["truncated"]
                print("PASS open SSE: status and first body visible before EOF, final response preserved")
                def settings(value):
                    replacement = settings_path.with_suffix(".tmp")
                    replacement.write_text(json.dumps(value))
                    replacement.replace(settings_path)

                mapping = {"id": "map", "enabled": True, "fromURL": "http://source.invalid/api/*",
                           "toURL": f"http://127.0.0.1:{httpd.server_port}/mapped/", "preserveHost": False}
                configuration = {"mappingEnabled": True, "mappings": [mapping], "includes": [], "excludes": []}
                settings(configuration)
                def mapped_request(path):
                    url = "http://source.invalid/api/" + path
                    result = subprocess.run(["curl", "--silent", "--show-error", "--fail", "--noproxy", "",
                        "--proxy", f"http://127.0.0.1:{proxy_port}", "-H", "X-Marker: retained",
                        "--data-binary", "original body", url], capture_output=True, timeout=10)
                    assert result.returncode == 0, result.stderr
                    body = json.loads(result.stdout)
                    assert body == {"path": "/mapped/" + path, "host": f"127.0.0.1:{httpd.server_port}",
                                    "marker": "retained", "body": "original body"}, body
                    return url

                mapped_url = mapped_request("suffix?q=kept")
                while True:
                    event = events.get(timeout=10)
                    if event["type"] == "response" and event["flow"]["url"] == mapped_url:
                        break
                assert event["flow"]["mappedURL"] == f"http://127.0.0.1:{httpd.server_port}/mapped/suffix?q=kept"
                assert event["flow"]["host"] == "source.invalid"
                configuration["excludes"] = [{"id":"exclude", "enabled":True, "location":"source.invalid"}]
                settings(configuration)
                excluded_url = mapped_request("excluded")
                configuration["excludes"] = []
                configuration["includes"] = [{"id":"include", "enabled":True, "location":"other.invalid"}]
                settings(configuration)
                not_included_url = mapped_request("not-included")
                configuration["includes"] = []
                settings(configuration)
                restored_url = mapped_request("restored")
                while True:
                    event = events.get(timeout=10)
                    assert event.get("flow", {}).get("url") not in (excluded_url, not_included_url), event
                    if event["type"] == "response" and event["flow"]["url"] == restored_url:
                        break
                print("PASS Map Remote: suffix/query/body/headers, original URL, recording rules, dynamic reload")
                settings({"excludes":[{"id":"all-local", "enabled":True, "location":"localhost"}]})
                httpd.release_sse.clear()
                excluded_sse = f"http://localhost:{httpd.server_port}/events"
                with socket.create_connection(("127.0.0.1", proxy_port), timeout=5) as client:
                    client.sendall((f"GET {excluded_sse} HTTP/1.1\r\nHost: localhost:{httpd.server_port}\r\nConnection: close\r\n\r\n").encode())
                    received = b""
                    while b"data: hello\n\n" not in received:
                        part = client.recv(65536)
                        assert part, "excluded SSE ended before its first body chunk"
                        received += part
                    assert not httpd.release_sse.is_set(), "first chunk must arrive before server EOF"
                    httpd.release_sse.set()
                    while client.recv(65536):
                        pass
                excluded_large = f"http://localhost:{httpd.server_port}/large"
                result = subprocess.run(["curl", "--silent", "--show-error", "--fail", "--compressed", "--noproxy", "",
                    "--proxy", f"http://127.0.0.1:{proxy_port}", excluded_large], capture_output=True, timeout=10)
                assert result.returncode == 0 and result.stdout == b"hello-stream " * 220000
                settings(configuration)
                sentinel_url = mapped_request("after-excluded-streams")
                while True:
                    event = events.get(timeout=10)
                    assert event.get("flow", {}).get("url") not in (excluded_sse, excluded_large), event
                    if event["type"] == "response" and event["flow"]["url"] == sentinel_url:
                        break
                print("PASS excluded streaming: SSE first chunk before EOF, full large body, no capture events")
                settings({"includes":[{"id":"actual-target", "enabled":True, "location":"localhost"}]})
                actual_url = f"http://localhost:{httpd.server_port}/mapped/host-mismatch"
                with closing(http.client.HTTPConnection("127.0.0.1", proxy_port, timeout=10)) as client:
                    client.request("POST", actual_url, b"original body", {
                        "Host":"display.invalid:8443", "Content-Type":"text/plain", "X-Marker":"retained"})
                    response = client.getresponse()
                    body = json.loads(response.read())
                    assert response.status == 200
                    assert body["host"] == "display.invalid:8443", body
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    try:
                        event = events.get(timeout=max(0.1, deadline - time.monotonic()))
                    except queue.Empty as error:
                        raise AssertionError("Recording must match the actual target rather than Host") from error
                    assert event["type"] != "captureWarning", event
                    if event["type"] == "response" and event["flow"]["url"] == actual_url:
                        assert event["flow"]["host"] == "localhost"
                        assert any(header["name"].lower() == "host" and header["value"] == "display.invalid:8443"
                                   for header in event["flow"]["requestHeaders"])
                        break
                else:
                    raise AssertionError("Recording must match the actual target rather than Host")
                print("PASS actual target: Recording and original URL use destination, distinct Host preserved")

                # A normal draining consumer must retain every request and terminal
                # event while several uploads/responses are in flight concurrently.
                settings({})
                total_requests, concurrency, body_size = 32, 8, 65536
                expected = {f"http://localhost:{httpd.server_port}/upload?stress={index}":
                            (f"request-{index:02d}:".encode() + b"x" * body_size)[:body_size]
                            for index in range(total_requests)}
                started = time.monotonic()
                def parallel_upload(item):
                    url, payload = item
                    with closing(http.client.HTTPConnection("127.0.0.1", proxy_port, timeout=15)) as client:
                        client.request("POST", url, payload, {"Content-Type":"text/plain"})
                        response = client.getresponse()
                        assert response.status == 200 and response.read() == payload, url

                with ThreadPoolExecutor(max_workers=concurrency) as executor:
                    list(executor.map(parallel_upload, expected.items()))
                seen_requests, seen_responses = set(), set()
                deadline = time.monotonic() + 15
                while len(seen_responses) < total_requests and time.monotonic() < deadline:
                    try:
                        event = events.get(timeout=max(0.1, deadline - time.monotonic()))
                    except queue.Empty as error:
                        raise AssertionError(f"Concurrent events incomplete: requests={len(seen_requests)}, "
                                             f"responses={len(seen_responses)}/{total_requests}") from error
                    assert event["type"] != "captureWarning", event
                    flow = event.get("flow", {})
                    url = flow.get("url")
                    if url not in expected:
                        continue
                    if event["type"] == "request":
                        assert url not in seen_requests, "duplicate request event"
                        seen_requests.add(url)
                    elif event["type"] == "response":
                        assert url not in seen_responses, "duplicate terminal event"
                        assert flow["statusCode"] == 200
                        for side in ("requestBody", "responseBody"):
                            assert flow[side]["text"].encode() == expected[url]
                            assert flow[side]["byteCount"] == body_size and not flow[side]["truncated"]
                        seen_responses.add(url)
                assert seen_requests == seen_responses == set(expected), (len(seen_requests), len(seen_responses))
                elapsed = time.monotonic() - started
                print(f"PASS concurrent forwarding: {total_requests} requests, concurrency={concurrency}, "
                      f"{total_requests * body_size * 2} body bytes, all request/terminal events in {elapsed:.3f}s")
                conflict = subprocess.run(command, capture_output=True, text=True, timeout=10)
                assert conflict.returncode != 0
                assert '"type":"ready"' not in conflict.stdout
                print("PASS occupied port: failed without ready")
            finally:
                httpd.release_sse.set()
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill(); child.wait(timeout=5)
                for server in (httpd, httpsd):
                    server.shutdown(); server.server_close()
                if child.returncode not in (0, -15):
                    errors.seek(0); print(errors.read(), file=sys.stderr)
        print("Integration passed; proxy/server processes, certificates and temporary files cleaned")


if __name__ == "__main__":
    main()
