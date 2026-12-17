"""Real ws/wss forwarding and MQTT-over-WebSocket capture, using isolated certificates."""
import base64
import hashlib
import json
import os
from pathlib import Path
import queue
import socket
import socketserver
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time


ROOT = Path(__file__).resolve().parents[1]


def headers(connection):
    result = bytearray()
    while not result.endswith(b"\r\n\r\n"):
        chunk = connection.recv(1)
        if not chunk or len(result) > 65536:
            raise RuntimeError("Incomplete handshake")
        result.extend(chunk)
    return bytes(result)


def read_exact(connection, length):
    result = bytearray()
    while len(result) < length:
        chunk = connection.recv(length - len(result))
        if not chunk:
            raise RuntimeError("Unexpected socket EOF")
        result.extend(chunk)
    return bytes(result)


def send_frame(connection, opcode, body, masked=False, final=True):
    length = len(body)
    head = bytes([(128 if final else 0) | opcode])
    maskflag = 128 if masked else 0
    if length < 126:
        head += bytes([maskflag | length])
    elif length < 65536:
        head += bytes([maskflag | 126]) + struct.pack("!H", length)
    else:
        head += bytes([maskflag | 127]) + struct.pack("!Q", length)
    if masked:
        key = b"mask"
        head += key
        body = bytes(value ^ key[index % 4] for index, value in enumerate(body))
    connection.sendall(head + body)


def read_frame(connection):
    first, second = read_exact(connection, 2)
    length = second & 127
    if length in (126, 127):
        length = int.from_bytes(read_exact(connection, 2 if length == 126 else 8), "big")
    key = read_exact(connection, 4) if second & 128 else None
    body = read_exact(connection, length)
    if key:
        body = bytes(value ^ key[index % 4] for index, value in enumerate(body))
    return first & 15, body, bool(first & 128)


def read_message(connection):
    opcode, body, final = read_frame(connection)
    chunks = [body]
    while not final:
        continuation, body, final = read_frame(connection)
        assert continuation == 0
        chunks.append(body)
    return opcode, b''.join(chunks)


class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            connection = self.request
            if getattr(self.server, "tls", None):
                connection = self.server.tls.wrap_socket(connection, server_side=True)
            request = headers(connection).decode("latin1")
            values = {line.split(":", 1)[0].lower(): line.split(":", 1)[1].strip()
                      for line in request.split("\r\n")[1:] if ":" in line}
            accepted = base64.b64encode(hashlib.sha1((values["sec-websocket-key"] +
                "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
            reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accepted + "\r\n"
            if "sec-websocket-protocol" in values:
                reply += "Sec-WebSocket-Protocol: mqtt\r\n"
            connection.sendall((reply + "\r\n").encode())
            while True:
                opcode, body = read_message(connection)
                send_frame(connection, opcode, body)
                if opcode == 8:
                    return
        except (OSError, RuntimeError):
            return


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def reserve_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def main():
    with tempfile.TemporaryDirectory(prefix="star-raft-sockets-") as temporary:
        folder = Path(temporary)
        cert, key = folder / "upstream.pem", folder / "upstream.key"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-keyout", str(key), "-out", str(cert), "-subj", "/CN=localhost",
                        "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1"], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        plain = Server(("127.0.0.1", 0), Echo)
        secure = Server(("127.0.0.1", 0), Echo)
        secure.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        secure.tls.load_cert_chain(cert, key)
        for server in (plain, secure):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        proxy_port, events, all_events = reserve_port(), queue.Queue(), []
        conf = folder / "ca"
        environment = os.environ.copy()
        commands = folder / "commands"
        commands.mkdir(mode=0o700)
        environment["STAR_RAFT_COMMAND_DIRECTORY"] = str(commands)
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        proc = subprocess.Popen([str(Path(sys.executable).with_name("mitmdump")), "-q", "-s",
            str(ROOT / "engine/capture_addon.py"), "--listen-host", "127.0.0.1", "--listen-port", str(proxy_port),
            "--set", "connection_strategy=lazy", "--set", f"confdir={conf}",
            "--set", f"ssl_verify_upstream_trusted_ca={cert}"], stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, env=environment)
        def reader():
            for line in proc.stdout:
                try:
                    value = json.loads(line)
                    all_events.append(value)
                    events.put(value)
                except ValueError:
                    pass
        threading.Thread(target=reader, daemon=True).start()
        def wait_for(predicate):
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                value = events.get(timeout=max(0.1, deadline - time.monotonic()))
                if predicate(value):
                    return value
            raise AssertionError("Capture timeout")
        try:
            wait_for(lambda item: item["type"] == "ready")
            with socket.create_connection(("127.0.0.1", proxy_port), timeout=10) as failed:
                port = secure.server_address[1]
                failed.sendall(f"CONNECT localhost:{port} HTTP/1.1\r\nHost: localhost:{port}\r\n\r\n".encode())
                assert b"200" in headers(failed).split(b"\r\n", 1)[0]
                try:
                    ssl.create_default_context().wrap_socket(failed, server_hostname="localhost")
                except ssl.SSLCertVerificationError:
                    pass
                else:
                    raise AssertionError("Untrusted temporary CA accepted")
            failure = wait_for(lambda item: item["type"] == "connectionDiagnostic")
            assert "客户端 TLS" in failure["message"] and f":{port}" in failure["message"]
            for tls, mqtt in ((False, False), (True, False), (False, True), (True, True)):
                server = secure if tls else plain
                port = server.server_address[1]
                connection = socket.create_connection(("127.0.0.1", proxy_port), timeout=10)
                if tls:
                    connection.sendall(f"CONNECT localhost:{port} HTTP/1.1\r\nHost: localhost:{port}\r\n\r\n".encode())
                    assert b"200" in headers(connection).split(b"\r\n", 1)[0]
                    context = ssl.create_default_context(cafile=str(conf / "mitmproxy-ca-cert.pem"))
                    connection = context.wrap_socket(connection, server_hostname="localhost")
                target = f"http://localhost:{port}/socket" if not tls else "/socket"
                request = f"GET {target} HTTP/1.1\r\nHost: localhost:{port}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
                if mqtt:
                    request += "Sec-WebSocket-Protocol: mqtt\r\n"
                connection.sendall((request + "\r\n").encode())
                assert b"101" in headers(connection).split(b"\r\n", 1)[0]
                if mqtt:
                    connect = b"\x10\x0e\0\4MQTT\4\2\0\x3c\0\2id"
                    publish = b"\x32\x0c\0\1t\0\7payload"
                    subscribe = b"\x82\x08\0\x09\0\3a/#\1"
                    for content in (connect, publish[:4], publish[4:] + subscribe):
                        send_frame(connection, 2, content, masked=True)
                        assert read_message(connection) == (2, content)
                else:
                    for opcode, content in ((1, b'{"hello":"socket"}'), (2, b"\0\xffbinary"), (1, b"x" * 100000), (1, b"y" * 150000)):
                        send_frame(connection, opcode, content, masked=True)
                        assert read_message(connection) == (opcode, content)
                opened = wait_for(lambda e: e.get("flow", {}).get("webSocket", {}).get("state") == "open")
                handshake = opened["flow"]["socketDiagnostics"]
                assert handshake["clientConnected"] and handshake["serverConnected"] and handshake["responseAt"]
                if tls:
                    assert handshake["clientTLS"] and handshake["serverTLS"]
                if not mqtt:
                    for opcode, content in ((1, b"edited text"), (2, b"\xff" * 131072)):
                        command = {"flowID": opened["flow"]["id"], "kind": "text" if opcode == 1 else "binary",
                                   "payload": base64.b64encode(content).decode()}
                        staging = commands / "draft"
                        staging.write_text(json.dumps(command))
                        staging.replace(commands / "socket-replay.json")
                        assert read_message(connection) == (opcode, content)
                send_frame(connection, 8, struct.pack("!H", 1000) + b"done", masked=True)
                assert read_message(connection)[0] == 8
                connection.close()
                closed = wait_for(lambda item: item["type"] == "update" and item.get("flow", {}).get("webSocket", {}).get("state") == "closed")
                assert closed["flow"]["webSocket"]["closeCode"] == 1000
                print("PASS", "wss" if tls else "ws", "+ MQTT" if mqtt else "text/binary/large", "bidirectional forwarding and close")
            messages = [item["socketMessage"] for item in all_events if item["type"] == "webSocketMessage"]
            assert len(messages) == 36, len(messages)
            assert any(not item.get("truncated") and item["byteCount"] == 100000 for item in messages)
            assert any(item.get("truncated") and item["byteCount"] == 150000 for item in messages)
            assert any(packet.get("topic") == "t" and packet.get("qos") == 1 for item in messages for packet in item.get("mqtt", []))
            assert any(packet.get("topics") == ["a/#"] for item in messages for packet in item.get("mqtt", []))
            assert not any(item["type"] == "captureWarning" for item in all_events)
            print("PASS 36 incremental messages including live text/binary resend, MQTT split/coalesced Topic/QoS/subscription, capped capture, no loss warnings")
        finally:
            proc.terminate()
            try: proc.wait(timeout=5)
            except subprocess.TimeoutExpired: proc.kill(); proc.wait(timeout=5)
            errors = proc.stderr.read()
            if proc.returncode not in (0, -15):
                print(errors, file=sys.stderr)
            for server in (plain, secure):
                server.shutdown()
                server.server_close()


if __name__ == "__main__": main()
