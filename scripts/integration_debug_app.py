"""Exercise AppStore control commands against local HTTP servers with isolated storage."""
import http.server
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[1]


class Echo(http.server.BaseHTTPRequestHandler):
    observed = []

    def log_message(self, *args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        self.observed.append((self.server.server_port, self.path, self.headers.get("Host"), body))
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def build_harness(directory):
    # Build directly from the same sources as the application, substituting only its entry point.
    core = sorted((ROOT / "Sources/CaptureCore").glob("*.swift"))
    subprocess.run([
        "swiftc", "-emit-library", "-emit-module", "-module-name", "CaptureCore", *core,
        "-o", directory / "libCaptureCore.dylib", "-emit-module-path", directory / "CaptureCore.swiftmodule",
    ], check=True)
    application = sorted(p for p in (ROOT / "Sources/BangCapture").glob("*.swift") if p.name != "App.swift")
    binary = directory / "harness"
    subprocess.run([
        "swiftc", "-parse-as-library", "-I", directory, "-L", directory, "-lCaptureCore",
        *application, ROOT / "engine/tests/DebugAppHarness.swift", "-o", binary,
    ], check=True)
    return binary


def main():
    with tempfile.TemporaryDirectory(prefix="star-raft-debug-app-") as temporary:
        directory = Path(temporary)
        binary = build_harness(directory)
        suite = f"StarRaft.DebugHarness.{uuid4()}"
        mitmdump = Path(sys.executable).with_name("mitmdump")
        with (http.server.ThreadingHTTPServer(("127.0.0.1", 0), Echo) as server,
              http.server.ThreadingHTTPServer(("127.0.0.1", 0), Echo) as target):
            for endpoint in (server, target):
                threading.Thread(target=endpoint.serve_forever, daemon=True).start()
            try:
                with socket.socket() as listener:
                    listener.bind(("127.0.0.1", 0))
                    port = listener.getsockname()[1]
                subprocess.run([
                    binary, str(port), mitmdump, f"http://localhost:{server.server_port}",
                    f"http://localhost:{target.server_port}", directory / "app-data", suite,
                ], cwd=ROOT, timeout=40, check=True)
                expected = [(target.server_port, "/edited", "edited-virtual.test", b"request-edit")]
                assert Echo.observed[:1] == expected, Echo.observed
                assert [(p, path, body) for p, path, _, body in Echo.observed[1:]] == [
                    (target.server_port, '/paused', b'forward'),
                    (target.server_port, '/resumed', b'again'),
                    (target.server_port, '/resumed', b'again')], Echo.observed
            finally:
                server.shutdown()
                target.shutdown()
                subprocess.run(["defaults", "delete", suite], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    main()
