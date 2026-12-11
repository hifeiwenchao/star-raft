"""Verify the packaged proxy, addon, and certificate using only loopback and a temporary CA."""
import http.client
import http.server
import queue
import socket
import tempfile
import threading
import time

from portable.runtime import CaptureRuntime


def run():
    payload = "星舟 capture smoke".encode()

    class Origin(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *_):
            pass

    events = queue.Queue()

    def wait_for(predicate):
        deadline = time.monotonic() + 40
        while True:
            try:
                event = events.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                raise RuntimeError("Timed out waiting for a proxy event") from None
            if event["type"] == "runtimeState" and event["state"] == "failed":
                raise RuntimeError(event["message"])
            if predicate(event):
                return event

    with tempfile.TemporaryDirectory() as directory, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Origin) as origin:
        runtime = CaptureRuntime(events.put, directory=directory)
        server_thread = threading.Thread(target=origin.serve_forever, daemon=True)
        server_thread.start()
        try:
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                port = probe.getsockname()[1]
            runtime.start("127.0.0.1", port)
            wait_for(lambda event: event["type"] == "ready")
            if not runtime.certificate_path.is_file():
                raise RuntimeError("Missing public CA certificate")
            url = f"http://127.0.0.1:{origin.server_port}/portable-smoke"
            client = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
            try:
                client.request("GET", url)
                response = client.getresponse()
                if response.status != 200 or response.read() != payload:
                    raise RuntimeError("Proxy returned an unexpected HTTP response")
            finally:
                client.close()
            response = wait_for(lambda event: event["type"] == "response" and event["flow"]["url"] == url)
            if response["flow"]["responseBody"]["text"] != payload.decode():
                raise RuntimeError("Captured body differs from the original")
            runtime.stop()
            wait_for(lambda event: event["type"] == "runtimeState" and event["state"] == "stopped")
            # Reusing both the port and CA catches orphaned native engine processes.
            certificate = runtime.certificate_path.read_bytes()
            runtime.start("127.0.0.1", port)
            wait_for(lambda event: event["type"] == "ready")
            if runtime.certificate_path.read_bytes() != certificate:
                raise RuntimeError("Restart unexpectedly replaced the CA")
        finally:
            runtime.stop()
            origin.shutdown()
            server_thread.join()


if __name__ == "__main__":
    run()
