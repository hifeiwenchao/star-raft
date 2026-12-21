"""Automatic diagnostics. Only fixed labels and numeric locations enter the outbox."""
import http.client
import json
import os
import re
import sys
import tempfile
import threading
import time
import uuid

from portable.telemetry import APP_ID, StartupReport, api_post, enable, read_grant

MODULES = ('__main__', 'portable.app', 'portable.runtime', 'portable.live', 'portable.live_ui',
           'portable.session', 'portable.filters', 'portable.capture_model', 'portable.update_ui',
           'portable.updates', 'portable.mqtt_comparison', 'portable.feedback', 'portable.feedback_ui',
           'tkinter', 'threading')
ERRORS = (ValueError, TypeError, AttributeError, KeyError, IndexError, RuntimeError, OSError,
          MemoryError, AssertionError, ZeroDivisionError, OverflowError, RecursionError)
OS_NAME = {'win32': 'windows', 'linux': 'linux', 'darwin': 'macos'}.get(sys.platform, 'other')


def post(body):
    return api_post('crash', body)


def accepted(data):
    try:
        value = json.loads(data)
        return (isinstance(value, dict) and type(value.get('code')) is int and value['code'] == 0
                and value.get('message') == 'ok' and 'data' in value and value['data'] is None)
    except (ValueError, RecursionError):
        return False


def location(trace):
    frames = []
    while trace and len(frames) < 128:
        module = trace.tb_frame.f_globals.get('__name__')
        if module in MODULES:
            frames.append(f'{module}:{trace.tb_lineno}')
        trace = trace.tb_next
    return '\n'.join(reversed(frames))


def safe_entry(entry):
    """Reject damaged cached records before writing them back or sending any data."""
    try:
        body = entry['body']
        if (set(entry) != {'body', 'rejected'} or type(entry['rejected']) is not bool
                or set(body) != {'app_id', 'installation_id', 'event_id', 'version', 'timestamp',
                                 'level', 'exception', 'context', 'os'}
                or body['app_id'] != APP_ID or body['os'] != OS_NAME or type(body['timestamp']) is not int
                or body['level'] not in ('fatal', 'error')
                or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}', body['version'])):
            return False
        for key in ('installation_id', 'event_id'):
            if str(uuid.UUID(body[key], version=4)) != body[key]:
                return False
        error = body['exception']
        if error['type'] == 'EngineExit':
            return (body['level'] == 'error' and body['context'] == dict(module='engine', operation='run')
                    and set(error) == {'type', 'message', 'code'}
                    and error['message'] == 'Capture engine exited unexpectedly'
                    and re.fullmatch(r'-?[0-9]{1,10}', error['code']) is not None)
        if (body['context'] != dict(module='desktop', operation='main' if body['level'] == 'fatal' else 'callback')
                or set(error) - {'type', 'message', 'stack_trace'}
                or error['message'] != 'Unhandled application exception'
                or error['type'] != 'PythonException' and not any(error['type'] == t.__name__ for t in ERRORS)):
            return False
        if 'stack_trace' in error:
            frames = error['stack_trace'].split('\n')
            if len(frames) > 128:
                return False
            for frame in frames:
                module, _, line = frame.partition(':')
                if module not in MODULES or not re.fullmatch(r'[0-9]{1,10}', line):
                    return False
        return True
    except (KeyError, TypeError, ValueError, AttributeError):
        return False


class CrashReporter:
    def __init__(self, directory, version):
        self.identity = StartupReport(directory)
        self.file = self.identity.directory / 'crashes.json'
        self.disabled_file = self.identity.directory / 'crashes.disabled'
        self.permission = self.identity.directory / 'crashes.enabled'
        self.grant = None
        self.version = version
        self.enabled = False
        self.lock = threading.RLock()
        self.cancel = threading.Event()
        self.worker = None
        self.eligible = set()
        self.reset()

    @property
    def authorized(self):
        return self.enabled and self.grant is not None and read_grant(self.permission) == self.grant

    def reset(self):
        self.state = dict(events=[], attempts=[], retry=0)
        self.eligible.clear()

    def save(self):
        with tempfile.NamedTemporaryFile(dir=self.file.parent, delete=False) as temp:
            name = temp.name
            temp.write(json.dumps(dict(self.state, grant=str(self.grant)), separators=(',', ':')).encode())
        try:
            os.replace(name, self.file)
        finally:
            if os.path.exists(name):
                os.unlink(name)

    def set_enabled(self, enabled):
        with self.lock:
            if self.enabled == enabled:
                return
            if enabled:
                self.identity.installation()
                self.reset()
                self.grant = uuid.uuid4()
                self.save()
                self.disabled_file.unlink(missing_ok=True)
                enable(self.permission, self.grant)
                self.cancel = threading.Event()
                self.enabled = True
                return
            self.permission.unlink(missing_ok=True)
            self.grant = None
            self.enabled = False
            self.cancel.set()
            self.worker = None
            self.reset()
            self.file.unlink(missing_ok=True)

    def prune(self, now):
        events = self.state['events']
        events[:] = [e for e in events if now-604800 <= e['body']['timestamp'] <= now+300][-20:]
        self.eligible.intersection_update(e['body']['event_id'] for e in events)
        self.state['attempts'] = [t for t in self.state['attempts'] if t >= now-60]

    def restore(self):
        self.reset()
        if not self.file.exists() or self.file.stat().st_size > 6 << 20:
            return
        try:
            saved = json.loads(self.file.read_bytes())
            if saved.get('grant') == str(self.grant):
                self.state = dict(events=[e for e in saved['events'][-20:] if safe_entry(e)],
                                  attempts=[t for t in saved['attempts'] if type(t) is int],
                                  retry=saved['retry'] if type(saved['retry']) is int else 0)
        except (ValueError, TypeError, AttributeError, KeyError, RecursionError):
            # A damaged queue must not make an existing consent impossible to revoke.
            self.reset()

    def launch(self):
        with self.lock:
            try:
                if self.enabled:
                    return
                # The old client created a crash queue even without consent.
                self.grant = read_grant(self.permission)
                if self.grant is None or self.disabled_file.exists():
                    self.file.unlink(missing_ok=True)
                    return
                self.restore()
                self.prune(int(time.time()))
                self.eligible = set([e['body']['event_id'] for e in self.state['events'] if not e['rejected']][:5])
                self.save()
                self.enabled = True
                self.schedule()
            except (OSError, ValueError, TypeError, AttributeError, KeyError, RecursionError):
                self.enabled = False
                self.reset()

    def capture(self, kind, trace=None, *, fatal=False, code=None):
        if not self.enabled or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}', self.version):
            return
        try:
            if code is not None:
                exception = dict(type='EngineExit', message='Capture engine exited unexpectedly', code=str(int(code)))
                context = dict(module='engine', operation='run')
            else:
                label = next((item.__name__ for item in ERRORS if kind is item), 'PythonException')
                exception = dict(type=label, message='Unhandled application exception')
                if stack := location(trace):
                    exception['stack_trace'] = stack
                context = dict(module='desktop', operation='main' if fatal else 'callback')
            with self.lock:
                if not self.authorized:
                    return
                now = int(time.time())
                body = dict(app_id=APP_ID, installation_id=self.identity.installation(), event_id=str(uuid.uuid4()),
                            version=self.version, timestamp=now, level='fatal' if fatal else 'error', exception=exception,
                            context=context, os=OS_NAME)
                self.state['events'].append(dict(body=body, rejected=False))
                self.prune(now)
                self.save()
                if not fatal:
                    self.eligible.add(body['event_id'])
                    self.schedule()
        except (OSError, ValueError, RuntimeError, MemoryError):
            pass

    def schedule(self):
        if self.eligible and self.worker is None:
            self.worker = threading.Thread(target=self.drain, args=(self.cancel,), daemon=True)
            self.worker.start()

    def drain(self, cancel):
        delay = 5
        try:
            while not cancel.is_set():
                with self.lock:
                    if cancel.is_set() or not self.authorized:
                        return
                    now = int(time.time())
                    self.prune(now)
                    entry = next((e for e in self.state['events'] if not e['rejected'] and e['body']['event_id'] in self.eligible), None)
                    if entry is None:
                        self.save()
                        self.worker = None
                        return
                    attempts = self.state['attempts']
                    wait = max(self.state['retry'], attempts[0]+61 if len(attempts) >= 5 else 0) - now
                    if wait <= 0:
                        body = json.dumps(entry['body'], sort_keys=True, separators=(',', ':')).encode()
                        if len(body) > 262144 or len(entry['body']['exception'].get('stack_trace', '').encode()) > 131072:
                            entry['rejected'] = True
                            continue
                        attempts.append(now)
                        self.save()
                if wait > 0:
                    cancel.wait(min(3600, wait))
                    continue
                if cancel.is_set() or not self.authorized:
                    return
                try:
                    status, retry, data = post(body)
                except (OSError, http.client.HTTPException):
                    status, retry, data = 503, None, b''
                with self.lock:
                    if cancel.is_set() or not self.authorized:
                        return
                    if status == 429 or 500 <= status <= 599:
                        try:
                            seconds = int(retry or (60 if status == 429 else 0))
                        except ValueError:
                            seconds = 60
                        self.state['retry'] = int(time.time()) + min(604801, max(delay, seconds)) + 1
                        delay = min(3600, delay*2)
                    elif entry in self.state['events']:
                        delay = 5
                        if status == 200 and accepted(data):
                            self.state['events'].remove(entry)
                        else:
                            entry['rejected'] = True
                    self.save()
        except (OSError, ValueError, KeyError, TypeError, AttributeError, OverflowError):
            with self.lock:
                if not cancel.is_set():
                    self.worker = None

    def install(self, root):
        original, thread_original, ui_original = sys.excepthook, threading.excepthook, root.report_callback_exception

        def fatal(kind, exc, trace):
            if not issubclass(kind, (KeyboardInterrupt, SystemExit)):
                self.capture(kind, trace, fatal=True)
            original(kind, exc, trace)

        def background(args):
            if args.exc_type is not SystemExit and args.thread is not self.worker:
                self.capture(args.exc_type, args.exc_traceback)
            thread_original(args)

        def callback(kind, exc, trace):
            self.capture(kind, trace)
            ui_original(kind, exc, trace)

        sys.excepthook, threading.excepthook, root.report_callback_exception = fatal, background, callback
