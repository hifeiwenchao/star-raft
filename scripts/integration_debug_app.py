"""Compile real AppStore with only storage/preferences isolated, then test control round trip."""
import http.server
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]

class Echo(http.server.BaseHTTPRequestHandler):
    observed = []
    def log_message(self, *args): pass
    def do_POST(self):
        body=self.rfile.read(int(self.headers['Content-Length'])); self.observed.append((self.server.server_port,self.path,self.headers.get('Host'),body))
        self.send_response(200);self.send_header('Content-Type','text/plain');self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)

def main():
    with tempfile.TemporaryDirectory(prefix='star-raft-debug-app-') as temporary:
        directory=Path(temporary)
        source=(ROOT/'Sources/BangCapture/App.swift').read_text()
        start=source.index('@main\nstruct StarRaftApp');end=source.index('@MainActor\nfinal class AppStore')
        source=source[:start]+source[end:]
        start=source.index('  var certificateDirectory: URL {');end=source.index('\n  var proxySettingsFile:',start)
        source=source[:start]+'  var certificateDirectory: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["STAR_RAFT_DEBUG_TEST_DIRECTORY"]!) }\n'+source[end:]
        # No user defaults are read/written during this test; all other logic is production.
        source=source.replace('UserDefaults.standard','UserDefaults(suiteName: "StarRaft.DebugHarness")!')
        (directory/'AppState.swift').write_text(source)
        objects=list((ROOT/'.build/arm64-apple-macosx/debug/CaptureCore.build').glob('*.o'))
        sources=[p for p in (ROOT/'Sources/BangCapture').glob('*.swift') if p.name!='App.swift']
        binary=directory/'harness'
        subprocess.run(['swiftc','-parse-as-library','-I',str(ROOT/'.build/arm64-apple-macosx/debug/Modules'),*map(str,objects),*map(str,sources),str(directory/'AppState.swift'),str(ROOT/'engine/tests/DebugAppHarness.swift'),'-o',str(binary)],check=True)
        server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Echo)
        target=http.server.ThreadingHTTPServer(('127.0.0.1',0),Echo)
        threading.Thread(target=server.serve_forever,daemon=True).start()
        threading.Thread(target=target.serve_forever,daemon=True).start()
        with socket.socket() as listener:listener.bind(('127.0.0.1',0));port=listener.getsockname()[1]
        env=dict(os.environ,STAR_RAFT_DEBUG_TEST_DIRECTORY=str(directory),STAR_RAFT_MITMDUMP=str(Path(sys.executable).with_name('mitmdump')))
        try:
            subprocess.run([str(binary),str(port),env['STAR_RAFT_MITMDUMP'],f'http://localhost:{server.server_port}',f'http://localhost:{target.server_port}'],cwd=ROOT,env=env,timeout=40,check=True)
            assert Echo.observed==[(target.server_port,'/edited','edited-virtual.test',b'request-edit')],Echo.observed
        finally:
            server.shutdown();server.server_close()
            target.shutdown();target.server_close()
            # The suite is test-owned; leave regular user preferences untouched.
            subprocess.run(['defaults','delete','StarRaft.DebugHarness'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)

if __name__=='__main__':main()
