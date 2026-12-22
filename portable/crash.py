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

from portable.telemetry import APP_ID, StartupReport, accepted, api_post, retry_seconds

MODULES = ('__main__', 'portable.app', 'portable.runtime', 'portable.live', 'portable.live_ui',
           'portable.session', 'portable.filters', 'portable.capture_model', 'portable.update_ui',
           'portable.updates', 'portable.mqtt_comparison', 'portable.feedback', 'portable.feedback_ui',
           'tkinter', 'threading')
ERRORS = (ValueError, TypeError, AttributeError, KeyError, IndexError, RuntimeError, OSError,
          MemoryError, AssertionError, ZeroDivisionError, OverflowError, RecursionError)
OS_NAME = {'win32': 'windows', 'linux': 'linux', 'darwin': 'macos'}.get(sys.platform, 'other')


def post(body):
    return api_post('crash', body)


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


def write_json(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        name = temp.name
        temp.write(json.dumps(value, separators=(',', ':')).encode())
    try:
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


class CrashReporter:
    def __init__(self, directory, version):
        self.identity = StartupReport(directory)
        self.file = self.identity.directory / 'crashes.json'
        self.permission = self.identity.directory / 'crash-consent.json'
        self.decision = None
        self.version = version
        self.started = False
        self.lock = threading.RLock()
        self.cancel = threading.Event()
        self.worker = None
        self.eligible = set()
        self.state = dict(events=[], attempts=[], retry=0)

    @property
    def enabled(self):
        return self.decision is not None and self.decision['allowed']

    def read_decision(self, installation):
        try:
            if self.permission.stat().st_size > 4096:
                return None
            value = json.loads(self.permission.read_bytes())
            denied = value.get('declined_at')
            if (value['app_id'] == APP_ID and value['installation_id'] == installation
                    and type(value['allowed']) is bool
                    and (denied is None or (not value['allowed'] and type(denied) is int and denied >= 0))
                    and str(uuid.UUID(value['grant'], version=4)) == value['grant']):
                return value
        except (FileNotFoundError, ValueError, KeyError, TypeError, AttributeError, RecursionError):
            pass
        return None

    def current(self):
        try:
            return (self.decision is not None
                    and self.identity.id_path.read_text(encoding='ascii') == self.decision['installation_id']
                    and self.read_decision(self.decision['installation_id']) == self.decision)
        except (OSError, ValueError):
            return False

    @property
    def authorized(self):
        return self.enabled and self.current()

    def save(self):
        if not self.current():
            raise OSError('本机诊断设置已变更')
        write_json(self.file, dict(self.state, grant=self.decision['grant']))

    def prune(self, now):
        events = self.state['events']
        events[:] = [e for e in events if now-604800 <= e['body']['timestamp'] <= now+300][-20:]
        self.eligible.intersection_update(e['body']['event_id'] for e in events)
        self.state['attempts'] = sorted(t for t in self.state['attempts'] if now-60 <= t <= now+300)[-5:]

    def read_queue(self):
        try:
            if self.file.stat().st_size <= 6 << 20:
                saved = json.loads(self.file.read_bytes())
                if isinstance(saved, dict) and isinstance(saved.get('events'), list):
                    return saved
        except (FileNotFoundError, ValueError, RecursionError):
            pass
        return {}

    def prepare(self):
        if self.decision is not None:
            if not self.current():
                raise OSError('本机诊断设置已变更')
            return
        installation = self.identity.installation()
        saved = self.read_queue()
        events = [e for e in saved.get('events', [])[-20:]
                  if safe_entry(e) and e['body']['installation_id'] == installation]
        decision = self.read_decision(installation)
        if decision is None:
            # A legacy UUID alone cannot prove which installation opted in.
            legacy = self.file.parent / 'crashes.enabled'
            grant = saved.get('grant')
            allowed = False
            if (not self.permission.exists() and events and len(events) == len(saved['events'])
                    and not (self.file.parent / 'crashes.disabled').exists() and legacy.is_file()):
                try:
                    allowed = str(uuid.UUID(legacy.read_text(encoding='ascii'), version=4)) == grant
                except ValueError:
                    pass
            decision = dict(app_id=APP_ID, installation_id=installation, allowed=allowed,
                            grant=grant if allowed else str(uuid.uuid4()))
            write_json(self.permission, decision)
            legacy.unlink(missing_ok=True)
        self.decision = decision
        if saved.get('grant') == decision['grant']:
            attempts = saved.get('attempts')
            self.state = dict(events=events,
                              attempts=[t for t in attempts if type(t) is int] if isinstance(attempts, list) else [],
                              retry=saved['retry'] if type(saved.get('retry')) is int else 0)
        self.prune(int(time.time()))
        self.save()

    def pending(self):
        return [e['body']['event_id'] for e in self.state['events'] if not e['rejected']][:5]

    def replay(self):
        self.eligible.update(self.pending())
        if self.eligible:
            self.schedule()

    def set_enabled(self, enabled):
        with self.lock:
            self.prepare()
            if enabled and self.enabled:
                return
            now = int(time.time())
            self.prune(now)
            decision = dict(self.decision, allowed=enabled)
            if enabled:
                decision.pop('declined_at', None)
            else:
                # Rotate before clearing. A leftover queue can never be replayed after a refusal.
                decision.update(grant=str(uuid.uuid4()), declined_at=now)
            write_json(self.permission, decision)
            self.decision = decision
            if enabled:
                self.cancel = threading.Event()
                self.replay()
            else:
                self.cancel.set()
                self.worker = None
                self.eligible.clear()
                self.state['events'].clear()
                self.save()

    def launch(self):
        """Return True only when this launch needs an explicit choice."""
        with self.lock:
            if self.started:
                return False
            self.started = True
            try:
                self.prepare()
                if self.enabled:
                    self.replay()
                    return False
                declined = self.decision.get('declined_at')
                return bool(self.pending()) and (declined is None or time.time() >= declined + 30 * 86400)
            except (OSError, ValueError):
                return False

    def capture(self, kind, trace=None, *, fatal=False, code=None):
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}', self.version):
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
                if not self.current():
                    return
                now = int(time.time())
                body = dict(app_id=APP_ID, installation_id=self.decision['installation_id'], event_id=str(uuid.uuid4()),
                            version=self.version, timestamp=now, level='fatal' if fatal else 'error', exception=exception,
                            context=context, os=OS_NAME)
                entry = dict(body=body, rejected=False)
                if not safe_entry(entry):
                    return
                self.state['events'].append(entry)
                self.prune(now)
                self.save()
                if self.enabled and not fatal:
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
                        seconds = retry_seconds(retry, 60 if status == 429 else 0)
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
