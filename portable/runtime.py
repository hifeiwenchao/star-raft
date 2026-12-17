"""Own one mitmdump subprocess and deliver the shared capture addon's JSON events."""
from __future__ import annotations

import json
import os
import re
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import threading


def mqtt_args(target, listener, proxy_port):
    if not target:
        return []
    match = re.fullmatch(r'(mqtts?)://([A-Za-z0-9.-]{1,253})(?::([0-9]{1,5}))?', target)
    if not match or not 1024 <= listener <= 65535 or listener == proxy_port:
        raise ValueError('请检查 MQTT 地址与本机端口，不能与 HTTP 代理端口相同。')
    scheme, host, port = match.groups()
    mode = 'tls' if scheme == 'mqtts' else 'tcp'
    remote = int(port) if port else (8883 if mode == 'tls' else 1883)
    if not 1 <= remote <= 65535 or (host.lower() in ('localhost', '127.0.0.1', '0.0.0.0') and remote in (listener, proxy_port)):
        raise ValueError('请检查上游端口，不能转发回本地监听地址。')
    return ['--mode', 'regular', '--mode', f'reverse:{mode}://{host}:{remote}@127.0.0.1:{listener}']


def _certificate_directory():
    if os.name == "nt":
        base = Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData" / "Local")
    else:
        base = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local" / "share")
    return base / "StarRaft" / "certificates"


def _resources():
    if getattr(sys, "frozen", False):
        root = Path(sys._MEIPASS) / "engine"
        executable = root / ("mitmdump.exe" if os.name == "nt" else "mitmdump")
    else:
        root = Path(__file__).resolve().parents[1] / "engine"
        scripts = Path(sys.prefix) / ("Scripts" if os.name == "nt" else "bin")
        executable = shutil.which("mitmdump", path=str(scripts)) or shutil.which("mitmdump")
    if not executable or not os.path.isfile(executable):
        raise FileNotFoundError("未找到抓包引擎 mitmdump，请重新安装星舟或检查开发环境。")
    addon = root / "capture_addon.py"
    if not addon.is_file():
        raise FileNotFoundError(f"缺少抓包插件：{addon}")
    return executable, addon


def _terminate(process):
    if process.poll() is not None:
        return
    try:
        if os.name == "nt":
            # The standalone engine can launch a bootloader child that owns the port.
            taskkill = Path(os.environ["SystemRoot"]) / "System32" / "taskkill.exe"
            subprocess.run([str(taskkill), "/T", "/F", "/PID", str(process.pid)],
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=4, creationflags=subprocess.CREATE_NO_WINDOW)
        else:
            os.killpg(process.pid, signal.SIGTERM)
        process.wait(timeout=3)
    except (OSError, subprocess.TimeoutExpired):
        if process.poll() is None:
            try:
                if os.name == "nt":
                    process.kill()
                else:
                    os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait(timeout=3)


class CaptureRuntime:
    """Callbacks run on worker threads and must only enqueue events for the GUI."""

    def __init__(self, callback, *, directory=None):
        self._callback = callback
        self._directory = Path(directory) if directory is not None else _certificate_directory()
        self._lock = threading.RLock()
        self._process = None
        self._reader = None
        self._reason = ""

    @property
    def certificate_path(self):
        return self._directory / "mitmproxy-ca-cert.cer"

    def _state(self, state, message=""):
        self._callback({"type": "runtimeState", "state": state, "message": message})

    def start(self, host, port, mqtt_target="", mqtt_port=11883):
        port = int(port)
        if not 1 <= port <= 65535 or not host.strip():
            raise ValueError("请填写监听地址及 1–65535 之间的端口。")
        executable, addon = _resources()
        with self._lock:
            if self._process is not None:
                raise RuntimeError("引擎正在运行或停止中。")
            self._directory.mkdir(mode=0o700, parents=True, exist_ok=True)
            env = os.environ.copy()
            for key in ("STAR_RAFT_COMMAND_DIRECTORY", "STAR_RAFT_PROXY_SETTINGS"):
                env.pop(key, None)
            if getattr(sys, "frozen", False):
                if "LD_LIBRARY_PATH_ORIG" in env:
                    env["LD_LIBRARY_PATH"] = env.pop("LD_LIBRARY_PATH_ORIG")
                else:
                    env.pop("LD_LIBRARY_PATH", None)
                env["PYINSTALLER_RESET_ENVIRONMENT"] = "1"
            env.update(PYTHONIOENCODING="utf-8", PYTHONDONTWRITEBYTECODE="1", PYTHONUNBUFFERED="1")
            process = subprocess.Popen([
                str(executable), "-q", "--set", "flow_detail=0", "--set", "termlog_verbosity=error",
                "--set", "connection_strategy=lazy", "-s", str(addon), "--listen-host", host,
                "--listen-port", str(port), "--set", f"confdir={self._directory}",
                *mqtt_args(mqtt_target, mqtt_port, port),
            ], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                start_new_session=os.name != "nt",
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0), env=env)
            self._process = process
            self._reason = ""
            self._state("starting")
            self._reader = threading.Thread(target=self._read, args=(process,), daemon=True)
            self._reader.start()

    def _timeout(self, process):
        with self._lock:
            if self._process is not process or self._reason or self._ready:
                return
            self._reason = "抓包引擎启动超时。"
        _terminate(process)

    def _read(self, process):
        timer = threading.Timer(30, self._timeout, args=(process,))
        self._ready = False
        timer.daemon = True
        timer.start()
        diagnostic = ""
        limit = 16 * 1024 * 1024 + 2
        try:
            with process.stdout as stream:
                while line := stream.readline(limit + 1):
                    if len(line) > limit:
                        while not line.endswith(b"\n") and (line := stream.readline(limit)):
                            pass
                        self._callback({"type": "captureWarning", "message": "超长引擎事件已跳过。"})
                        continue
                    try:
                        event = json.loads(line)
                    except (ValueError, UnicodeError):
                        diagnostic = line[-2048:].decode("utf-8", "replace").strip()
                        continue
                    if not isinstance(event, dict) or not isinstance(event.get("type"), str):
                        continue
                    if event["type"] == "ready":
                        with self._lock:
                            self._ready = True
                            if not self._reason:
                                self._state("running")
                        timer.cancel()
                    self._callback(event)
        finally:
            timer.cancel()
            code = process.wait()
            with self._lock:
                reason = self._reason
                self._process = self._reader = None
                if reason == "stop":
                    self._state("stopped")
                elif self._ready and not reason:
                    self._callback(dict(type="runtimeState", state="failed", exitCode=code,
                                        message=diagnostic or f"引擎已退出（{code}）。"))
                else:
                    self._state("failed", reason or diagnostic or f"引擎已退出（{code}）。")

    def stop(self):
        with self._lock:
            process, reader = self._process, self._reader
            if process is None:
                return
            self._reason = "stop"
        _terminate(process)
        if reader is not threading.current_thread():
            reader.join(timeout=3)
