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


API_HOST = 'api.feiwenchao.com'
APP_ID = 'star-raft'


def send_https(host, path, body, content_type, timeout):
    # Direct TLS only. No cookies, inherited proxy settings or automatic redirects.
    conn = http.client.HTTPSConnection(host, timeout=timeout)
    try:
        conn.request('POST', path, body, {'Content-Type': content_type, 'User-Agent': 'StarRaft'})
        response = conn.getresponse()
        data = response.read(65537) if response.status == 200 else b''
        return response.status, response.getheader('Retry-After'), data if len(data) <= 65536 else b''
    finally:
        conn.close()


def api_post(endpoint, body):
    # The server may spend up to 45 seconds verifying feedback images.
    maximum, timeout = {'report': (4096, 2), 'crash': (262144, 10),
                        'oss_token': (32768, 10), 'feedback/submit': (32768, 60)}[endpoint]
    if len(body) > maximum:
        raise ValueError('请求体积超过限制')
    return send_https(API_HOST, '/api/telemetry/v1/' + endpoint, body, 'application/json', timeout)


def post(body):
    return api_post('report', body)


def read_grant(path):
    """This local grant changes on each opt-in. Never send it to the API."""
    try:
        return uuid.UUID(path.read_text(encoding='ascii'))
    except (OSError, ValueError):
        return None


def enable(path, grant=None):
    grant = grant or uuid.uuid4()
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        temp.write(str(grant).encode())
    try:
        os.replace(temp.name, path)
    finally:
        if os.path.exists(temp.name):
            os.unlink(temp.name)
    return grant


class StartupReport:
    def __init__(self, directory):
        self.directory = directory / 'telemetry'
        self.legacy_id = self.directory / 'installation'
        self.id_path = self.legacy_id if self.legacy_id.exists() else self.directory / 'installation-v2'
        self.permission = self.directory / 'startup.enabled'
        self.cancel = threading.Event()
        self.started = False

    @property
    def enabled(self):
        return read_grant(self.permission) is not None

    def set_enabled(self, enabled):
        if enabled:
            if not self.enabled:
                self.installation()
                enable(self.permission)
        else:
            self.permission.unlink(missing_ok=True)
            self.cancel.set()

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

    def launch(self, version):
        if self.started:
            return
        self.started = True
        if self.enabled:
            threading.Thread(target=self.report, args=(version,), daemon=True).start()

    def report(self, version):
        grant = read_grant(self.permission)
        if not grant or self.cancel.is_set() or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}', version):
            return False
        try:
            installation = self.installation()
        except (ValueError, OSError):
            return False
        started = time.time()
        body = json.dumps(dict(app_id=APP_ID, installation_id=installation, event_id=str(uuid.uuid4()),
                               event='startup', version=version, os={'win32': 'windows', 'linux': 'linux',
                               'darwin': 'macos'}.get(sys.platform, 'other'))).encode()
        for delay in (5, 30, None):
            if self.cancel.is_set() or read_grant(self.permission) != grant or time.time() - started >= 86400:
                return False
            try:
                status, retry, result = post(body)
            except (OSError, http.client.HTTPException):
                status, retry = 503, None
            if self.cancel.is_set() or read_grant(self.permission) != grant:
                return False
            if status == 200:
                try:
                    code = json.loads(result)['code']
                    return type(code) is int and code == 0
                except (ValueError, KeyError, TypeError, RecursionError):
                    return False
            if delay is None or (status != 429 and not 500 <= status <= 599):
                return False
            try:
                seconds = float(retry or 0)
            except ValueError:
                return False
            wait = max(delay, seconds) + random.random()
            if not math.isfinite(seconds) or time.time() - started + wait >= 86400 or self.cancel.wait(wait):
                return False
