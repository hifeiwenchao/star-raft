"""Exercise native MQTT through an isolated loopback TCP/TLS reverse listener."""
import json
from pathlib import Path
import queue
import socket
import ssl
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]


def port():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]


def receive(sock, size):
    data = b''
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise EOFError('socket closed')
        data += chunk
    return data


def exercise(folder, tls):
    scheme = 'tls' if tls else 'tcp'
    with socket.socket() as server:
        server.bind(('127.0.0.1', 0))
        server.listen()
        server.settimeout(10)
        target = server.getsockname()[1]
        listener = port()
        conf = folder / 'ca'
        proc = subprocess.Popen([str(Path(sys.executable).with_name('mitmdump')), '-q', '-s',
            str(ROOT / 'engine/capture_addon.py'), '--mode', 'regular', '--listen-host', '127.0.0.1',
            '--listen-port', str(port()), '--mode', f'reverse:{scheme}://localhost:{target}@127.0.0.1:{listener}',
            '--set', 'connection_strategy=lazy', '--set', f'confdir={conf}',
            '--set', f'ssl_verify_upstream_trusted_ca={folder / "cert.pem"}'], stdout=subprocess.PIPE, text=True)
        events = queue.Queue()

        def read():
            for line in proc.stdout:
                if line.startswith('{'):
                    events.put(json.loads(line))

        def broker():
            conn, _ = server.accept()
            conn.settimeout(6)
            if tls:
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                context.load_cert_chain(folder / 'cert.pem', folder / 'key.pem')
                conn = context.wrap_socket(conn, server_side=True)
            with conn:
                assert receive(conn, 2) == b'\xc0\x00'
                conn.sendall(b'\xd0\x00\x30\x05\x00\x01tok')

        try:
            threading.Thread(target=read, daemon=True).start()
            while events.get(timeout=10)['type'] != 'ready':
                pass
            threading.Thread(target=broker, daemon=True).start()
            client = socket.create_connection(('127.0.0.1', listener), 6)
            if tls:
                context = ssl.create_default_context(cafile=str(conf / 'mitmproxy-ca-cert.pem'))
                client = context.wrap_socket(client, server_hostname='localhost')
            with client:
                client.sendall(b'\xc0\x00')
                assert receive(client, 9) == b'\xd0\x00\x30\x05\x00\x01tok'
            packets, opened = [], None
            while True:
                event = events.get(timeout=5)
                if event['type'] == 'request':
                    opened = event['flow']
                if event['type'] == 'webSocketMessage':
                    assert opened and event['flowID'] == opened['id']
                    packets.extend(event['socketMessage']['mqtt'])
                if event['type'] == 'update' and event['flow']['webSocket']['state'] == 'closed':
                    break
            assert [p['packetType'] for p in packets] == ['PINGREQ', 'PINGRESP', 'PUBLISH'], packets
            assert packets[-1]['payloadText'] == 'ok'
            print('PASS native MQTT', scheme, opened['scheme'])
        finally:
            proc.terminate()
            proc.wait(timeout=8)


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                        '-keyout', str(root / 'key.pem'), '-out', str(root / 'cert.pem'), '-subj', '/CN=localhost',
                        '-addext', 'subjectAltName=DNS:localhost,IP:127.0.0.1'], check=True, stderr=subprocess.DEVNULL)
        for mode in (False, True):
            exercise(root, mode)
