"""Process-local startup reporting. No event queue on disk."""
import http.client
import json
import math
import os
import random
import re
import sys
import tempfile
import threading
import time
import uuid


def post(body):
    # Direct TLS connection: no proxy, cookie jar or automatic redirects.
    conn = http.client.HTTPSConnection('www.feiwenchao.com', timeout=2)
    try:
        conn.request('POST', '/api/telemetry/v1/report', body, {'Content-Type': 'application/json'})
        response = conn.getresponse()
        return response.status, response.getheader('Retry-After'), response.read(4097) if response.status == 200 else b''
    finally:
        conn.close()


class StartupReport:
    def __init__(self, directory):
        self.directory = directory / 'telemetry'
        self.legacy_id = self.directory / 'installation'
        self.id_path = self.legacy_id if self.legacy_id.exists() else self.directory / 'installation-v2'
        self.consent = self.directory / 'enabled'
        self.cancel = threading.Event()
        self.started = False

    @property
    def enabled(self):
        try:
            return self.consent.read_bytes() == b'yes'
        except FileNotFoundError:
            # Legacy opt-out removed the flag but retained the original ID.
            return not self.legacy_id.exists()
        except OSError:
            return False

    def installation(self):
        if not self.id_path.exists():
            self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
            # Publish a complete UUID only if another process has not won the race.
            with tempfile.NamedTemporaryFile(dir=self.directory, delete=False) as temp:
                path = temp.name
                temp.write(str(uuid.uuid4()).encode())
            try:
                os.link(path, self.id_path)
            except FileExistsError:
                pass
            finally:
                os.unlink(path)
        value = self.id_path.read_text(encoding='ascii')
        if str(uuid.UUID(value, version=4)) != value:
            raise ValueError('安装标识无效')
        return value

    def configure(self, enabled):
        if not enabled:
            self.cancel.set()
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=self.directory, delete=False) as temp:
            temp.write(b'yes' if enabled else b'no')
        try:
            os.replace(temp.name, self.consent)
        finally:
            if os.path.exists(temp.name):
                os.unlink(temp.name)

    def launch(self, version):
        if self.started:
            return
        self.started = True
        if self.enabled:
            threading.Thread(target=self.report, args=(version,), daemon=True).start()

    def report(self, version):
        if not self.enabled or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}', version):
            return False
        try:
            installation = self.installation()
        except (ValueError, OSError):
            return False
        started = time.time()
        body = json.dumps(dict(app_id='star-raft', installation_id=installation, event_id=str(uuid.uuid4()),
                               event='startup', version=version, os={'win32': 'windows', 'linux': 'linux',
                               'darwin': 'macos'}.get(sys.platform, 'other'))).encode()
        for delay in (5, 30, None):
            if self.cancel.is_set() or not self.enabled or time.time() - started >= 86400:
                return False
            try:
                status, retry, result = post(body)
            except (OSError, http.client.HTTPException):
                status, retry = 503, None
            if status == 200:
                try:
                    code = json.loads(result)['code']
                    return type(code) is int and code == 0
                except (ValueError, KeyError, TypeError, RecursionError):
                    return False
            if delay is None or not self.enabled or (status != 429 and not 500 <= status <= 599):
                return False
            try:
                seconds = float(retry or 0)
            except ValueError:
                return False
            wait = max(delay, seconds) + random.random()
            if not math.isfinite(seconds) or time.time() - started + wait >= 86400 or self.cancel.wait(wait):
                return False
