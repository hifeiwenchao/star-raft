"""Single-use response preview worker; the UI sends one UTF-8 JSON document on stdin."""
import base64
import ctypes
import json
import os
from pathlib import Path
import resource
import sys

MAX_INPUT = 4 << 20
MAX_BODY = 1 << 20
MAX_SCRIPT = 128 << 10


def restrict_worker():
    """Allow pure computation and imports from this Python distribution only."""
    if sys.platform != "darwin":
        raise RuntimeError("解密运行环境需要 macOS")
    resource.setrlimit(resource.RLIMIT_CPU, (5, 6))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    runtime = Path(getattr(sys, "_MEIPASS", sys.base_prefix)).resolve()
    if getattr(sys, "frozen", False) and runtime.name == "Frameworks":
        runtime = runtime.parent
    profile = """(version 1)
(deny default)
(allow file-read* file-map-executable (subpath (param "RUNTIME")) (literal (param "ARCHIVE")) (subpath "/System/Library") (subpath "/usr/lib"))
(allow file-read* (literal "/dev/urandom") (literal "/dev/random") (literal "/dev/null"))
(allow sysctl-read)
"""
    sandbox = ctypes.CDLL("/usr/lib/libsandbox.1.dylib")
    initialize = sandbox.sandbox_init_with_parameters
    initialize.argtypes = [ctypes.c_char_p, ctypes.c_uint64,
                           ctypes.POINTER(ctypes.c_char_p), ctypes.POINTER(ctypes.c_char_p)]
    initialize.restype = ctypes.c_int
    parameters = (ctypes.c_char_p * 5)(b"RUNTIME", os.fsencode(runtime),
                                        b"ARCHIVE", os.fsencode(Path(sys.executable).resolve()), None)
    error = ctypes.c_char_p()
    if initialize(profile.encode(), 0, parameters, ctypes.byref(error)):
        if error.value:
            sandbox.sandbox_free_error(error)
        raise RuntimeError("无法启动解密脚本隔离环境")



def decrypt_request(message):
    script = message["script"]
    if not isinstance(script, str) or len(script.encode()) > MAX_SCRIPT:
        raise ValueError("脚本超过 128 KiB 或格式错误")
    body = base64.b64decode(message["body"], validate=True)
    if len(body) > MAX_BODY:
        raise ValueError("响应超过 1 MiB")
    context = {key: message[key] for key in ("url", "method", "requestHeaders", "responseHeaders")}
    namespace = {"__name__": "__star_raft_rule__"}
    exec(compile(script, "<解密规则>", "exec"), namespace)
    method = namespace.get("decrypt")
    if not callable(method):
        raise ValueError("脚本需要定义 decrypt(body, context)")
    result = method(body, context)
    if isinstance(result, bytes):
        if len(result) > MAX_BODY:
            raise ValueError("解密结果超过 1 MiB")
        result = result.decode("utf-8")
    if not isinstance(result, str):
        chunks, size = [], 0
        for chunk in json.JSONEncoder(ensure_ascii=False, allow_nan=False).iterencode(result):
            size += len(chunk.encode("utf-8"))
            if size > MAX_BODY:
                raise ValueError("解密结果超过 1 MiB")
            chunks.append(chunk)
        result = "".join(chunks)
    if len(result) > MAX_BODY or len(result.encode("utf-8")) > MAX_BODY:
        raise ValueError("解密结果超过 1 MiB")
    return result


def main():
    # Keep prints (including native writes to stdout) out of the result channel.
    with os.fdopen(os.dup(1), "wb") as output, open(os.devnull, "wb") as null:
        os.dup2(null.fileno(), 1)
        os.dup2(null.fileno(), 2)
        try:
            raw = sys.stdin.buffer.read(MAX_INPUT + 1)
            if len(raw) > MAX_INPUT:
                raise ValueError("解密输入超过 4 MiB")
            message = json.loads(raw)
            restrict_worker()
            response = {"text": decrypt_request(message)}
        except BaseException as exc:
            response = {"error": f"{type(exc).__name__}: {str(exc)[:1000]}"}
        output.write(json.dumps(response, ensure_ascii=True).encode("ascii"))


if __name__ == "__main__":
    main()
