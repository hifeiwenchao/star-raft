"""Local capture protocol: UTF-8 JSON lines, one complete snapshot per event."""
import asyncio
import base64
import codecs
import copy
import re
import hashlib
import stat
import json
import os
import mimetypes
import uuid
from mitmproxy import http
from pathlib import Path
from collections import OrderedDict, deque
import threading
import weakref
from urllib.parse import urlsplit, urlunsplit
import sys
import time
import zlib
import brotli
from mitmproxy.net.encoding import zstd
from email.message import Message


MAX_BODY = 1024 * 1024
MAX_SOCKET_MESSAGE = 128 * 1024
MAX_SOCKET_COMMAND = 192 * 1024
MAX_MQTT_CONNECTIONS = 32
MAX_MQTT_PREVIEW = 16 * 1024


class MQTTDecoder:
    """Bounded directional MQTT byte streams, including packets split across WS messages."""
    NAMES = {1: "CONNECT", 2: "CONNACK", 3: "PUBLISH", 4: "PUBACK", 5: "PUBREC",
             6: "PUBREL", 7: "PUBCOMP", 8: "SUBSCRIBE", 9: "SUBACK", 10: "UNSUBSCRIBE",
             11: "UNSUBACK", 12: "PINGREQ", 13: "PINGRESP", 14: "DISCONNECT", 15: "AUTH"}

    def __init__(self, maximum=512 * 1024):
        self.maximum = maximum
        self.buffers = {True: bytearray(), False: bytearray()}
        self.skip = {True: 0, False: 0}
        self.disabled = set()
        self.version = 4

    @staticmethod
    def variable(data, start):
        value = 0
        for count in range(4):
            if start + count >= len(data):
                return None
            digit = data[start + count]
            value += (digit & 127) << (count * 7)
            if digit < 128:
                return value, start + count + 1
        raise ValueError("Malformed MQTT remaining length")

    @staticmethod
    def string(data, start):
        if start + 2 > len(data):
            raise ValueError("Incomplete MQTT string")
        length = int.from_bytes(data[start:start + 2], "big")
        end = start + 2 + length
        if end > len(data):
            raise ValueError("Incomplete MQTT string")
        return bytes(data[start + 2:end]).decode("utf-8", errors="replace"), end

    @staticmethod
    def properties(data, start):
        parsed = MQTTDecoder.variable(data, start)
        if parsed is None or parsed[0] + parsed[1] > len(data):
            raise ValueError("Incomplete MQTT 5 properties")
        return parsed[0] + parsed[1]

    def feed(self, content, from_client):
        # Consume incrementally, never copy an arbitrarily large WS message into the parser.
        result, offset = [], 0
        if from_client in self.disabled:
            return result
        buffer = self.buffers[from_client]
        while offset < len(content):
            if self.skip[from_client]:
                count = min(self.skip[from_client], len(content) - offset)
                self.skip[from_client] -= count
                offset += count
                continue
            room = self.maximum - len(buffer)
            count = min(room, len(content) - offset)
            buffer.extend(content[offset:offset + count])
            offset += count
            while len(buffer) >= 2:
                try:
                    parsed = self.variable(buffer, 1)
                except ValueError as error:
                    result.append({"packetType": "INVALID", "error": str(error)})
                    buffer.clear()
                    return result
                if parsed is None:
                    break
                size, header = parsed
                total = header + size
                # A partial next packet belongs to the feed in which it completes.
                if len(buffer) < total <= self.maximum:
                    break
                if len(result) >= 64:
                    direction = "客户端 → 服务端" if from_client else "服务端 → 客户端"
                    result.append({"packetType": "LIMIT",
                                   "error": f"单次收到的 MQTT 报文超过 64 个，已暂停 {direction} 方向的解析。原始消息仍会抓取。"})
                    buffer.clear()
                    self.disabled.add(from_client)
                    return result
                if total > self.maximum:
                    result.append({"packetType": self.NAMES.get(buffer[0] >> 4, "INVALID"),
                                   "error": f"MQTT packet exceeds {self.maximum} byte inspection limit"})
                    consumed = min(total, len(buffer))
                    del buffer[:consumed]
                    self.skip[from_client] = total - consumed
                    break
                first = buffer[0]
                body = bytes(buffer[header:total])
                del buffer[:total]
                try:
                    result.append(self.packet(first, body))
                except (ValueError, IndexError) as error:
                    result.append({"packetType": self.NAMES.get(first >> 4, "INVALID"), "error": str(error)})
            if room == 0:
                buffer.clear()
                result.append({"packetType": "INVALID", "error": "MQTT buffer limit reached"})
                return result
        return result

    def packet(self, first, data):
        kind = first >> 4
        if kind not in self.NAMES:
            raise ValueError("Invalid MQTT packet type")
        if kind != 3 and (first & 15) != (2 if kind in (6, 8, 10) else 0):
            raise ValueError("Invalid MQTT fixed-header flags")
        result = {"packetType": self.NAMES[kind]}
        if kind == 1:
            protocol, position = self.string(data, 0)
            if protocol not in ("MQTT", "MQIsdp") or position + 4 > len(data):
                raise ValueError("Invalid MQTT CONNECT")
            version = data[position]
            if version not in (3, 4, 5):
                raise ValueError("Unsupported MQTT protocol version")
            self.version = version
            # No CONNECT payload/client ID/username/password are included in parsed fields.
        elif kind == 3:
            qos = (first >> 1) & 3
            if qos == 3:
                raise ValueError("Invalid MQTT QoS")
            topic, position = self.string(data, 0)
            result.update(topic=topic.encode("utf-8")[:512].decode("utf-8", errors="ignore"), qos=qos)
            if len(topic.encode("utf-8")) > 512:
                result["error"] = "MQTT topic preview truncated to 512 bytes"
            if qos:
                if position + 2 > len(data):
                    raise ValueError("Missing MQTT packet ID")
                result["packetID"] = self.packet_id(data[position:position + 2])
                position += 2
            if self.version == 5:
                position = self.properties(data, position)
            payload = data[position:position + MAX_MQTT_PREVIEW]
            try:
                result["payloadText"] = payload.decode("utf-8")
            except UnicodeDecodeError:
                result["payloadBase64"] = base64.b64encode(payload).decode("ascii")
            if len(data) - position > MAX_MQTT_PREVIEW:
                warning = f"MQTT payload preview truncated to {MAX_MQTT_PREVIEW} bytes"
                result["error"] = f"{result['error']}; {warning}" if "error" in result else warning
        elif kind in (8, 10):
            if len(data) < 2:
                raise ValueError("Missing MQTT packet ID")
            result["packetID"] = self.packet_id(data[:2])
            position = self.properties(data, 2) if self.version == 5 else 2
            topics = []
            while position < len(data):
                topic, position = self.string(data, position)
                topics.append(topic.encode("utf-8")[:512].decode("utf-8", errors="ignore"))
                if len(topic.encode("utf-8")) > 512:
                    result["error"] = "MQTT topic preview truncated to 512 bytes"
                if kind == 8:
                    if position == len(data):
                        raise ValueError("Missing MQTT subscription options")
                    position += 1
                if len(topics) >= 128 and position < len(data):
                    result["error"] = "MQTT topic list preview limited to 128"
                    break
            result["topics"] = topics
        elif kind in (4, 5, 6, 7, 9, 11):
            if len(data) < 2:
                raise ValueError("Missing MQTT packet ID")
            result["packetID"] = self.packet_id(data[:2])
        return result

    @staticmethod
    def packet_id(data):
        value = int.from_bytes(data, "big")
        if value == 0:
            raise ValueError("Invalid MQTT packet ID zero")
        return value


class BodyBudget:
    """Account retained prefixes only, evicting the oldest live collector first."""
    def __init__(self, maximum=64 * 1024 * 1024):
        self.maximum = max(0, maximum)
        self.used = 0
        self.collectors = OrderedDict()

    def reserve(self, collector, count):
        if collector.released:
            return False
        key = id(collector)
        if key not in self.collectors:
            self.collectors[key] = weakref.ref(collector)
        while self.used + count > self.maximum:
            if not self.collectors:
                return False
            _, reference = next(iter(self.collectors.items()))
            oldest = reference()
            if oldest is None:
                self.collectors.popitem(last=False)
                continue
            oldest.release("engine-body-budget")
            if collector.released:
                return False
        self.used += count
        collector.retained += count
        return True

    def forget(self, collector):
        self.used -= collector.retained
        collector.retained = 0
        self.collectors.pop(id(collector), None)


def _event_cost(value):
    # Conservative retained-object/potential JSON size bound, without serialization
    # or UTF-8 copies on the network loop. JSON escaping costs at most six bytes.
    if isinstance(value, str):
        return 64 + len(value) * 6
    if isinstance(value, dict):
        return 128 + sum(_event_cost(k) + _event_cost(v) for k, v in value.items())
    if isinstance(value, (list, tuple)):
        return 64 + sum(_event_cost(v) for v in value)
    return 32


class EventWriter:
    """Nonblocking producers; one bounded queue and one daemon own JSON/stdout."""
    CONTROL = {"ready", "breakpoint", "breakpointError", "breakpointEnd", "proxySettingsStatus"}
    END_BYTES = 2048  # An ID plus a bounded, engine-generated completion message.
    LINE_LIMIT = 16 * 1024 * 1024

    def __init__(self, sink=None, maximum_events=256, maximum_bytes=32 * 1024 * 1024):
        self.sink = sink
        self.maximum_events = maximum_events
        self.maximum_bytes = maximum_bytes
        self.queue = deque()
        self.queued_bytes = 0
        self.inflight_bytes = 0
        self.inflight = False
        self.pending_ends = set()
        self.dropped = 0
        self.skipped_breakpoints = 0
        self.closed = False
        self.condition = threading.Condition()
        self.thread = None

    @property
    def queued_events(self):
        with self.condition:
            return len(self.queue)

    def _make_room(self, kind, slots, available):
        """Keep FIFO order. Preempt only the events needed for this admission."""
        if slots <= 0 or available < 0:
            return False
        if len(self.queue) < slots and self.queued_bytes <= available:
            return True
        if kind == "update":
            return False
        removed = set()
        released = 0
        for updates_only in (True, False):
            if not updates_only and kind not in self.CONTROL:
                break
            for index, (old, size) in enumerate(self.queue):
                if old["type"] in self.CONTROL or (old["type"] == "update") != updates_only:
                    continue
                removed.add(index)
                released += size
                if len(self.queue) - len(removed) < slots and self.queued_bytes - released <= available:
                    self.queue = deque(item for i, item in enumerate(self.queue) if i not in removed)
                    self.queued_bytes -= released
                    self.dropped += len(removed)
                    return True
        return False

    def submit(self, event):
        cost = _event_cost(event)
        kind = event["type"]
        breakpoint_id = event.get("breakpointID")
        flow_id = event.get("flow", {}).get("id")
        # Only unusually large breakpoint snapshots need the exact wire size up front.
        oversize = (kind == "breakpoint" and self.LINE_LIMIT < cost <= self.maximum_bytes
                    and len(self._line(event).encode("utf-8")) > self.LINE_LIMIT)
        with self.condition:
            if self.closed:
                return False
            if self.thread is None:
                if self.sink is None:
                    self.sink = sys.stdout
                self.thread = threading.Thread(target=self._run, name="star-raft.events", daemon=True)
                self.thread.start()
            # Superseded intermediate snapshots need not occupy the queue.
            if flow_id or kind == "proxySettingsStatus":
                kept = deque()
                for old, size in self.queue:
                    if ((flow_id and old["type"] == "update" and old.get("flow", {}).get("id") == flow_id) or
                            kind == old["type"] == "proxySettingsStatus"):
                        self.queued_bytes -= size
                    else:
                        kept.append((old, size))
                self.queue = kept
            # Once a breakpoint can be shown, its end must always fit, even if
            # the output pipe stalls while the user is editing the request.
            if kind == "breakpointEnd":
                self.pending_ends.discard(breakpoint_id)
            reserved = len(self.pending_ends) + int(kind == "breakpoint")
            slots = self.maximum_events - reserved
            available = self.maximum_bytes - reserved * self.END_BYTES - self.inflight_bytes - cost

            accepted = not oversize and self._make_room(kind, slots, available)
            if not accepted:
                self.dropped += 1
                if kind == "breakpoint":
                    self.skipped_breakpoints += 1
            else:
                if kind == "breakpoint":
                    self.pending_ends.add(breakpoint_id)
                self.queue.append((event, cost))
                self.queued_bytes += cost
            self.condition.notify_all()
            return accepted

    @staticmethod
    def _line(event):
        return json.dumps(event, ensure_ascii=False, separators=(",", ":")) + "\n"

    def _write(self, event):
        line = self._line(event)
        if len(line.encode("utf-8")) > self.LINE_LIMIT:
            line = json.dumps({"type":"captureWarning", "message":"Event exceeded 16 MiB protocol limit", "droppedEvents":1}) + "\n"
        self.sink.write(line)
        self.sink.flush()

    def _run(self):
        warned = False
        while True:
            with self.condition:
                self.condition.wait_for(lambda: self.queue or self.dropped or self.closed)
                if not self.queue and not self.dropped and self.closed:
                    return
                # A busy producer must not starve the queue with consecutive warnings.
                if self.dropped and (not self.queue or (not warned and self.queue[0][0]["type"] != "ready")):
                    message = (f"有 {self.skipped_breakpoints} 个断点通知无法送达，已自动继续。"
                               if self.skipped_breakpoints else "Capture output overloaded; events were discarded")
                    event = {"type": "captureWarning", "message": message, "droppedEvents": self.dropped}
                    self.skipped_breakpoints = 0
                    self.dropped = 0
                    warned = True
                    size = 0
                else:
                    event, size = self.queue.popleft()
                    self.queued_bytes -= size
                    warned = False
                self.inflight, self.inflight_bytes = True, size
            try:
                self._write(event)
            except (OSError, ValueError):
                with self.condition:
                    self.queue.clear()
                    self.pending_ends.clear()
                    self.queued_bytes = 0
                    self.closed = True
                    self.dropped = 0
                return
            finally:
                with self.condition:
                    self.inflight, self.inflight_bytes = False, 0
                    self.condition.notify_all()

    def drain(self, timeout=1):
        with self.condition:
            return self.condition.wait_for(lambda: not self.queue and not self.inflight and not self.dropped, timeout)

    def close(self):
        with self.condition:
            self.closed = True
            self.condition.notify_all()
        if self.thread:
            self.thread.join(timeout=1)


class Location:
    """Validated host/location matcher; wildcards are suffix hosts and trailing paths."""
    def __init__(self, value, require_scheme=False):
        if not isinstance(value, str) or not value or value != value.strip():
            raise ValueError("Invalid location")
        if not value.isascii():
            raise ValueError("Use punycode for international domains and percent-encoding for URL paths/queries")
        self.has_scheme = "://" in value
        if require_scheme and not self.has_scheme:
            raise ValueError("Mapping source requires HTTP(S) URL")
        parsed = urlsplit(value if self.has_scheme else "//" + value)
        self.scheme = parsed.scheme.lower() if self.has_scheme else None
        if self.scheme not in (None, "http", "https") or parsed.username is not None or parsed.password is not None or parsed.fragment:
            raise ValueError("Only HTTP(S) locations without credentials/fragments are supported")
        self.host = (parsed.hostname or "").lower().rstrip(".")
        self.wild_host = self.host.startswith("*.")
        self.host = self.host[2:] if self.wild_host else self.host
        if not self.host or "*" in self.host or any(c.isspace() for c in self.host):
            raise ValueError("Invalid host wildcard")
        authority = parsed.netloc
        if authority.endswith(":"):
            raise ValueError("Empty port")
        explicit_port = None if authority.endswith(":*") else parsed.port
        if explicit_port is not None and not 1 <= explicit_port <= 65535:
            raise ValueError("Invalid port")
        self.any_port = authority.endswith(":*") or not self.has_scheme
        self.port = None if self.any_port else explicit_port if explicit_port is not None else (443 if self.scheme == "https" else 80)
        if not self.any_port and not 1 <= self.port <= 65535:
            raise ValueError("Invalid port")
        # A bare host may explicitly constrain its port, but without one matches all ports.
        if not self.has_scheme and explicit_port is not None:
            self.port, self.any_port = explicit_port, False
        self.path = parsed.path
        self.wild_path = self.path.endswith("*")
        if "*" in (self.path[:-1] if self.wild_path else self.path) or "*" in parsed.query:
            raise ValueError("Only a trailing path wildcard is supported")
        self.path = self.path[:-1] if self.wild_path else self.path
        self.query = parsed.query

    def matches(self, url):
        parsed = urlsplit(url)
        host = (parsed.hostname or "").lower().rstrip(".")
        port = parsed.port or (443 if parsed.scheme == "https" else 80)
        return ((not self.scheme or self.scheme == parsed.scheme)
                and (host == self.host or self.wild_host and host.endswith("." + self.host))
                and (self.any_port or port == self.port)
                and (not self.path or ((parsed.path or "/").startswith(self.path) if self.wild_path else (parsed.path or "/") == self.path))
                and (not self.query or parsed.query == self.query))


class RewriteRule:
    reserved_headers = {"content-length", "transfer-encoding", "content-encoding", "connection",
                        "upgrade", "host", "trailer", "te", "proxy-connection"}

    def __init__(self, row):
        self.location = Location(row["location"])
        self.stage, self.target, self.action = row["stage"], row["target"], row["action"]
        self.key, self.value = row["key"], row["value"]
        if ("?" in row["location"] or self.stage not in ("request", "response")
                or self.target not in ("header", "query", "json") or self.action not in ("set", "remove")
                or not isinstance(self.key, str) or not self.key or not isinstance(self.value, str)):
            raise ValueError("Invalid rewrite rule")
        if self.target == "header":
            if (not re.fullmatch(r"[A-Za-z0-9!#$%&'*+.^_`|~-]+", self.key)
                    or self.key.lower() in self.reserved_headers
                    or self.action == "set" and not re.fullmatch(r"[\t -~]*", self.value)):
                raise ValueError("Invalid rewrite header")
        elif self.target == "query" and self.stage != "request":
            raise ValueError("Query rewrites require the request stage")
        elif self.target == "json":
            if not self.key.startswith("/") or re.search(r"~(?![01])", self.key):
                raise ValueError("Invalid JSON pointer in rewrite rule")
            self.pointer = [part.replace("~1", "/").replace("~0", "~") for part in self.key[1:].split("/")]
            if self.action == "set":
                self.json_value = self.parse_json(self.value)

    @staticmethod
    def parse_json(value):
        def invalid_constant(token):
            raise ValueError("Invalid JSON constant")
        return json.loads(value, parse_constant=invalid_constant)

    def apply_field(self, message):
        fields = message.headers if self.target == "header" else message.query
        if self.action == "remove":
            if self.key in fields:
                del fields[self.key]
        else:
            fields[self.key] = self.value

    def apply_json(self, document):
        parent = document
        for i, token in enumerate(self.pointer):
            if isinstance(parent, list):
                if not re.fullmatch(r"0|[1-9][0-9]*", token) or len(token) > 12 or int(token) >= len(parent):
                    return False
                token = int(token)
            elif not isinstance(parent, dict):
                return False
            if i == len(self.pointer) - 1:
                if self.action == "remove":
                    if isinstance(parent, dict) and token not in parent:
                        return False
                    del parent[token]
                else:
                    parent[token] = copy.deepcopy(self.json_value)
                return True
            if isinstance(parent, dict) and token not in parent:
                return False
            parent = parent[token]
        return False


class Mapping:
    def __init__(self, row):
        self.source = Location(row["fromURL"], require_scheme=True)
        if not self.source.path and not self.source.wild_path:
            self.source.path = "/"
        Location(row["toURL"], require_scheme=True)
        self.target = urlsplit(row["toURL"])
        if "*" in row["toURL"]:
            raise ValueError("Mapping target must be a concrete URL")
        self.preserve_host = row.get("preserveHost", False)
        if not isinstance(self.preserve_host, bool):
            raise ValueError("Invalid preserveHost")

    def rewrite(self, url):
        if not self.source.matches(url):
            return None
        original = urlsplit(url)
        suffix = (original.path or "/")[len(self.source.path):] if self.source.wild_path else ""
        path = (self.target.path or "/") + suffix
        return urlunsplit((self.target.scheme, self.target.netloc, path,
                           self.target.query or original.query, ""))


class LocalMapping:
    def __init__(self, row):
        self.source = Location(row["fromURL"], require_scheme=True)
        if not self.source.path and not self.source.wild_path:
            self.source.path = "/"
        self.path = row["filePath"]
        if not isinstance(self.path, str) or not os.path.isabs(self.path):
            raise ValueError("Map Local requires an absolute file path")
        self.status = row.get("statusCode", 200)
        if type(self.status) is not int or not 200 <= self.status <= 599:
            raise ValueError("Invalid Map Local status code")
        self.mime = row.get("contentType", "")
        if not isinstance(self.mime, str) or any(ord(c) < 32 or ord(c) > 126 for c in self.mime):
            raise ValueError("Invalid Map Local content type")

    def response(self, method="GET"):
        try:
            # Never load directories/devices/FIFOs or an unbounded file into memory.
            import stat
            descriptor = os.open(self.path, os.O_RDONLY | os.O_NONBLOCK)
            with os.fdopen(descriptor, "rb") as source:
                if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                    raise ValueError("Only regular files are supported")
                content = source.read(16 * MAX_BODY + 1)
            if len(content) > 16 * MAX_BODY:
                raise ValueError("Local file exceeds 16 MiB")
            mime = self.mime or mimetypes.guess_type(self.path)[0] or "application/octet-stream"
            headers = {"Content-Type": mime}
            if self.status in (204, 205, 304):
                content = b""
            if method == "HEAD":
                headers["Content-Length"] = str(len(content))
                content = b""
            response = http.Response.make(self.status, content, headers)
            if method == "HEAD":
                response.headers["Content-Length"] = headers["Content-Length"]
            if self.status == 204:
                response.headers.pop("Content-Length", None)
            return response
        except (OSError, ValueError) as error:
            return http.Response.make(502, ("Star-Raft Map Local failed: " + str(error)).encode(),
                                      {"Content-Type": "text/plain; charset=utf-8"})


class BreakpointRule:
    def __init__(self, row):
        if "?" in row["location"]:
            raise ValueError("Breakpoint locations cannot contain queries")
        self.location = Location(row["location"])
        self.on_request, self.on_response = row.get("onRequest", True), row.get("onResponse", False)
        if type(self.on_request) is not bool or type(self.on_response) is not bool or not (self.on_request or self.on_response):
            raise ValueError("Invalid breakpoint stage")


class PacedReader:
    """Async wire-rate limit with backpressure, scoped to one proxy connection."""
    def __init__(self, reader, rate):
        self.reader, self.rate = reader, rate

    async def read(self, size):
        rate = self.rate()
        # Small chunks keep low rates responsive and avoid a large initial burst.
        data = await self.reader.read(min(size, max(1, min(16384, rate // 10))) if rate else size)
        if data and rate:
            await asyncio.sleep(len(data) / rate)
        return data

    def __getattr__(self, name):
        return getattr(self.reader, name)


class ProxySettings:
    def __init__(self, value):
        if not isinstance(value, dict):
            raise ValueError("Settings must be an object")
        self.mapping_enabled = value.get("mappingEnabled", False)
        if not isinstance(self.mapping_enabled, bool):
            raise ValueError("Invalid mappingEnabled")
        self.mappings = self._rows(value, "mappings", Mapping)
        self.local_mappings = self._rows(value, "localMappings", LocalMapping)
        self.breakpoints = self._rows(value, "breakpoints", BreakpointRule)
        self.rewrites = self._rows(value, "rewrites", RewriteRule)
        throttle = value.get("throttle", {})
        if not isinstance(throttle, dict) or type(throttle.get("enabled", False)) is not bool:
            raise ValueError("Invalid throttle settings")
        self.throttle = {"enabled": throttle.get("enabled", False)}
        for key, maximum in (("latencyMilliseconds", 60000), ("uploadBytesPerSecond", 1024 ** 3), ("downloadBytesPerSecond", 1024 ** 3)):
            amount = throttle.get(key, 0)
            if type(amount) is not int or not 0 <= amount <= maximum:
                raise ValueError("Invalid " + key)
            self.throttle[key] = amount
        self.includes = self._rows(value, "includes", self._recording_location)
        self.excludes = self._rows(value, "excludes", self._recording_location)

    @staticmethod
    def _recording_location(row):
        if "?" in row["location"]:
            raise ValueError("Recording locations cannot contain queries")
        return Location(row["location"])

    @staticmethod
    def _rows(value, name, factory):
        rows = value.get(name, [])
        if not isinstance(rows, list):
            raise ValueError("Rules must be arrays")
        result = []
        for row in rows:
            if not isinstance(row, dict) or not isinstance(row.get("id"), str) or not isinstance(row.get("enabled", True), bool):
                raise ValueError("Invalid rule")
            compiled = factory(row)
            if row.get("enabled", True):
                result.append(compiled)
        return result

    def records(self, url):
        return not any(rule.matches(url) for rule in self.excludes) and (not self.includes or any(rule.matches(url) for rule in self.includes))


class SettingsLoader:
    def __init__(self, status_callback=None):
        self.path = os.environ.get("STAR_RAFT_PROXY_SETTINGS")
        self.signature = None
        self.current_digest = None
        self.current = ProxySettings({})
        self.last_warning = None
        self.failed_signature = None
        self.retry_after = 0
        self.status_callback = status_callback

    def _status(self, loaded, digest, message):
        if self.status_callback:
            self.status_callback({"type": "proxySettingsStatus", "settingsLoaded": loaded,
                                  "settingsDigest": digest, "message": message})

    @staticmethod
    def _signature(info):
        return (info.st_mtime_ns, info.st_ctime_ns, info.st_ino, info.st_size)

    @classmethod
    def _read_snapshot(cls, path):
        # The UI replaces this file atomically. Use the opened inode for both
        # the bytes and the cache key, even if the path changed since stat().
        descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as source:
            info = os.fstat(source.fileno())
            if not stat.S_ISREG(info.st_mode):
                raise ValueError("Proxy settings must be a regular file")
            raw = source.read(MAX_BODY + 1)
        if len(raw) > MAX_BODY:
            raise ValueError("Proxy settings exceed 1 MiB")
        return cls._signature(info), raw

    def get(self):
        if not self.path:
            return self.current
        now = time.monotonic()
        signature, digest = None, None
        try:
            path = Path(self.path)
            info = path.stat()
            signature = self._signature(info)
            if signature == self.signature:
                # A transient stat failure may have reported rejection while the
                # cached file remained unchanged. Confirm recovery immediately,
                # before the failed-file retry throttle, using its loaded digest.
                if self.retry_after:
                    self.failed_signature, self.retry_after = None, 0
                    self._status(True, self.current_digest, "Proxy settings loaded")
                return self.current
            if signature == self.failed_signature and now < self.retry_after:
                return self.current
            if info.st_size > MAX_BODY:
                raise ValueError("Proxy settings exceed 1 MiB")
            signature, raw = self._read_snapshot(path)
            digest = hashlib.sha256(raw).hexdigest()
            candidate = ProxySettings(json.loads(raw.decode("utf-8")))
            self.current, self.signature = candidate, signature
            self.current_digest = digest
            self.failed_signature, self.retry_after = None, 0
            self._status(True, digest, "Proxy settings loaded")
        except (OSError, ValueError, KeyError, TypeError, RecursionError) as error:
            if signature == self.failed_signature and now < self.retry_after:
                return self.current
            self.failed_signature, self.retry_after = signature, now + 5
            self._status(False, digest, f"Proxy settings rejected; previous settings remain active: {error}")
            if self.last_warning is None or now - self.last_warning >= 5:
                print(f"Star-Raft proxy settings rejected: {error}", file=sys.stderr, flush=True)
                self.last_warning = now
        return self.current


def _headers(headers):
    if headers is None:
        return []
    return [{"name": k, "value": v} for k, v in headers.items(multi=True)]


def _body(message, streamed=None):
    if message is None or (message.raw_content is None and streamed is None):
        return None
    raw = bytes(streamed.sample) if streamed else message.get_content(strict=False)
    size = streamed.size if streamed else len(raw)
    mime = message.headers.get("content-type", "")
    media = mime.split(";", 1)[0].strip().lower()
    textual = not (streamed and streamed.binary) and (media.startswith("text/") or media in {
        "application/json", "application/xml", "application/javascript",
        "application/x-www-form-urlencoded", "application/graphql",
    } or media.endswith(("+json", "+xml")))
    reason = streamed.reason if streamed else None
    reason = reason or ("bodyLimit" if size > MAX_BODY else None)
    reason = reason or ("streamInProgress" if streamed and not streamed.complete else None)
    result = {"text": None, "base64": None, "byteCount": size,
              "wireByteCount": streamed.raw_size if streamed else len(message.raw_content or b""),
              "truncated": reason is not None, "truncationReason": reason, "mimeType": mime}
    sample = raw[:MAX_BODY]
    if textual:
        metadata = Message(); metadata["content-type"] = mime
        charset = metadata.get_content_charset() or "utf-8"
        try:
            # final=False tolerates only an incomplete final codepoint when truncated.
            decoder = codecs.getincrementaldecoder(charset)(errors="strict")
            result["text"] = decoder.decode(sample, final=not result["truncated"] and (not streamed or streamed.complete))
            return result
        except (LookupError, UnicodeDecodeError):
            pass
    result["base64"] = base64.b64encode(sample).decode("ascii")
    return result


def _certificate(flow):
    return flow.request.host.lower().rstrip(".") == "mitm.it"


class CaptureAddon:
    def __init__(self, writer=None, body_budget=None):
        self.writer = writer if writer is not None else EventWriter()
        self.settings = SettingsLoader(self.writer.submit)
        self.settings_task = None
        directory = os.environ.get("STAR_RAFT_COMMAND_DIRECTORY")
        self.command_directory = Path(directory) if directory else None
        self.active_sockets = weakref.WeakValueDictionary()
        self.pending_breakpoints = set()
        self.breakpoint_buffers = set()
        self._breakpoint_finalizers = {}
        self.breakpoint_timeout = 120
        self._original_handle_connection = None
        if body_budget is None:
            try:
                maximum = int(os.environ.get("STAR_RAFT_BODY_BUDGET_BYTES", 64 * 1024 * 1024))
            except ValueError:
                maximum = 64 * 1024 * 1024
            body_budget = BodyBudget(maximum)
        self.body_budget = body_budget
        # At most 16 active MQTT decoders, each with two <=256KiB streams.
        # Weak references avoid retaining completed/discarded flows.
        self.mqtt_decoders = weakref.WeakValueDictionary()

    def requestheaders(self, flow):
        if "capture_record" in flow.metadata:
            return
        request = flow.request
        original_url = request.url
        flow.metadata["capture_original"] = {"url": original_url, "scheme": request.scheme,
            "host": request.host, "path": request.path, "port": request.port}
        settings = self.settings.get()
        certificate = _certificate(flow)
        flow.metadata["capture_record"] = not certificate and settings.records(original_url)
        if not certificate:
            for mapping in settings.local_mappings:
                if mapping.source.matches(original_url):
                    flow.metadata["capture_local"] = True
                    return self._local_requestheaders(flow, mapping, settings)
        self._finish_requestheaders(flow, settings, certificate)

    async def _local_requestheaders(self, flow, mapping, settings):
        # Local files can live on slow/network volumes. Await their bounded read
        # without blocking every other connection on mitmproxy's event loop.
        flow.response = await asyncio.to_thread(mapping.response, flow.request.method)
        self._finish_requestheaders(flow, settings, False)

    def _finish_requestheaders(self, flow, settings, certificate):
        request = flow.request
        original_url = flow.metadata["capture_original"]["url"]
        if not certificate and not flow.metadata.get("capture_local") and settings.mapping_enabled:
            for mapping in settings.mappings:
                target = mapping.rewrite(original_url)
                if target is not None:
                    old_host = request.host_header
                    request.url = target
                    request.host_header = urlsplit(target).netloc
                    if mapping.preserve_host and old_host is not None:
                        request.host_header = old_host
                    flow.metadata["capture_mapped_url"] = request.url
                    break
        flow.metadata["capture_break_request"] = not certificate and any(
            rule.on_request and rule.location.matches(original_url) for rule in settings.breakpoints)
        flow.metadata["capture_break_response"] = not certificate and any(
            rule.on_response and rule.location.matches(original_url) for rule in settings.breakpoints)
        if not certificate and settings.rewrites:
            for stage in ("request", "response"):
                matches = [rule for rule in settings.rewrites if rule.stage == stage and rule.location.matches(original_url)]
                if matches:
                    flow.metadata["rewrite_rules_" + stage] = matches
            self._prepare_rewrites(flow, "request")
        self._stream(flow, "request")
        if self._records(flow):
            self._emit("request", flow)

    def _prepare_rewrites(self, flow, stage):
        rules = flow.metadata.pop("rewrite_rules_" + stage, ())
        if not rules:
            return
        message = getattr(flow, stage)
        previous_url = flow.request.url
        body_rules = []
        for rule in rules:
            if rule.target == "json":
                body_rules.append(rule)
            else:
                rule.apply_field(message)
                flow.metadata["capture_rewritten"] = True
        if stage == "request" and flow.request.url != previous_url:
            flow.metadata["capture_mapped_url"] = flow.request.url
        mime = message.headers.get("content-type", "").split(";", 1)[0].strip().lower()
        if body_rules and (mime == "application/json" or mime.endswith("+json")):
            if stage == "response" and (flow.request.method == "HEAD" or message.status_code in (204, 205, 304)):
                return
            if message.stream is True or "content-range" in message.headers:
                self.writer.submit({"type": "debugWarning", "message": "已跳过 JSON 改写：正文正在流式转发或仅包含部分范围"})
                return
            length = message.headers.get("content-length", "")
            if length.isascii() and length.isdecimal() and (len(length) > 15 or int(length) > MAX_BODY):
                self.writer.submit({"type": "debugWarning", "message": "已跳过 JSON 改写：正文超过 1 MiB"})
                return
            flow.metadata["rewrite_json_" + stage] = body_rules

    def _apply_json_rewrites(self, flow, stage):
        rules = flow.metadata.pop("rewrite_json_" + stage, ())
        if not rules:
            return
        message = getattr(flow, stage)
        raw = message.raw_content
        try:
            if raw is None or len(raw) > MAX_BODY:
                raise ValueError("正文未完整缓冲或超过 1 MiB")
            collector = RewriteBodyCollector(message.headers.get("content-encoding", ""))
            collector(raw)
            if raw:
                collector(b"")
            if collector.binary or collector.reason:
                raise ValueError("正文编码无法解码")
            document = RewriteRule.parse_json(collector.sample)
            changed = False
            for rule in rules:
                if rule.apply_json(document):
                    changed = True
            if not changed:
                return
            encoded = json.dumps(document, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")
            if len(encoded) > MAX_BODY:
                raise ValueError("改写后超过 1 MiB")
            message.content = encoded
            flow.metadata["capture_rewritten"] = True
            for key in ("etag", "content-md5", "digest", "content-digest", "repr-digest"):
                message.headers.pop(key, None)
        except (ValueError, UnicodeError, RecursionError, TypeError) as error:
            self.writer.submit({"type": "debugWarning", "message": "已跳过 JSON 改写：" + str(error)})

    def responseheaders(self, flow):
        self._prepare_rewrites(flow, "response")
        self._stream(flow, "response")
        if self._records(flow):
            self._emit("update", flow)

    def _stream(self, flow, side):
        if flow.metadata.get("capture_break_" + side) or flow.metadata.get("rewrite_json_" + side):
            key = (flow.id, side)
            if len(self.breakpoint_buffers) < 32:
                self.breakpoint_buffers.add(key)
                self._breakpoint_finalizers[key] = weakref.finalize(
                    flow, self._release_breakpoint_buffer, key)
                if flow.metadata.get("rewrite_json_" + side):
                    flow.metadata["rewrite_buffered_" + side] = True
                getattr(flow, side).stream = False
                return
            flow.metadata["capture_break_" + side] = False
            flow.metadata.pop("rewrite_json_" + side, None)
            self.writer.submit({"type":"debugWarning", "message":"已跳过正文调试：同时缓冲的正文已达到 32 个上限"})
        if not self._records(flow):
            # Excluded traffic still streams transparently; do not let mitmproxy
            # buffer an unbounded download or hold SSE until EOF. Its certificate
            # app uses ordinary buffered responses and remains untouched.
            if not _certificate(flow):
                getattr(flow, side).stream = True
            return
        message = getattr(flow, side)
        collector = BodyCollector(message.headers.get("content-encoding", ""),
                                  lambda: self._emit("update", flow), budget=self.body_budget)
        flow.metadata["capture_" + side] = collector
        message.stream = collector

    def _release_breakpoint_buffer(self, key):
        self.breakpoint_buffers.discard(key)
        finalizer = self._breakpoint_finalizers.pop(key, None)
        if finalizer:
            finalizer.detach()

    def running(self):
        # mitmproxy invokes running after proxyserver setup_servers has bound sockets.
        self._install_pacing()
        self._emit("ready")
        self.settings.get()
        if self.settings.path or self.command_directory:
            try:
                loop = asyncio.get_running_loop()
            except RuntimeError:
                return
            self.settings_task = loop.create_task(self._watch_settings())

    async def _watch_settings(self):
        while True:
            await asyncio.sleep(1)
            self.settings.get()
            if self.command_directory:
                self._read_socket_commands()

    def _read_socket_commands(self):
        from itertools import islice
        from mitmproxy import ctx
        for path in islice(self.command_directory.glob("socket-*.json"), 16):
            try:
                with path.open("rb") as source:
                    data = source.read(MAX_SOCKET_COMMAND + 1)
                path.unlink()
                if len(data) > MAX_SOCKET_COMMAND:
                    raise ValueError("命令过大")
                command = json.loads(data)
                flow = self.active_sockets.get(command["flowID"])
                if flow is None or not flow.live or flow.websocket.timestamp_end is not None:
                    raise ValueError("连接已关闭")
                content = base64.b64decode(command["payload"], validate=True)
                kind = command["kind"]
                if kind not in ("text", "binary") or len(content) > MAX_SOCKET_MESSAGE:
                    raise ValueError("消息格式或大小无效")
                if kind == "text":
                    content.decode("utf-8")
                ctx.master.commands.call("inject.websocket", flow, False, content, kind == "text")
            except (ValueError, KeyError, TypeError, OSError, RuntimeError) as exc:
                self.writer.submit({"type": "debugWarning", "message": "WebSocket 重发失败：" + str(exc)})

    def _install_pacing(self):
        # mitmproxy 12's HTTP streaming callback cannot await. The pinned adapter
        # paces transport reads instead, before protocol parsing, without blocking
        # unrelated connections or changing HTTP/WebSocket payloads.
        from mitmproxy import ctx, version
        has_master = True
        try:
            # Breakpoint buffering bounds are independent of rate-adapter support.
            ctx.options.update(stream_large_bodies="1m")
        except AttributeError:
            has_master = False  # Unit tests without a running mitmproxy master.
        if version.VERSION != "12.3.1":
            self.writer.submit({"type":"debugWarning", "message":"弱网限速不支持当前引擎版本，需要 mitmproxy 12.3.1"})
            return
        if self._original_handle_connection is not None or not has_master:
            return
        from mitmproxy.proxy.server import ConnectionHandler
        original = ConnectionHandler.handle_connection
        self._original_handle_connection = original
        addon = self
        async def paced(handler, connection):
            transport = handler.transports[connection]
            reader = transport.reader
            key = "uploadBytesPerSecond" if connection is handler.client else "downloadBytesPerSecond"
            def rate():
                settings = addon.settings.current.throttle
                return settings[key] if settings["enabled"] else 0
            transport.reader = PacedReader(reader, rate)
            await original(handler, connection)
        ConnectionHandler.handle_connection = paced

    def done(self):
        for key in list(self._breakpoint_finalizers):
            self._release_breakpoint_buffer(key)
        if self._original_handle_connection:
            from mitmproxy.proxy.server import ConnectionHandler
            ConnectionHandler.handle_connection = self._original_handle_connection
            self._original_handle_connection = None
        if self.settings_task:
            self.settings_task.cancel()
        self.writer.close()

    def request(self, flow):
        self._apply_json_rewrites(flow, "request")
        settings = self.settings.current.throttle
        delay = settings["latencyMilliseconds"] / 1000 if settings["enabled"] and not _certificate(flow) else 0
        if flow.metadata.get("capture_break_request") or delay:
            return self._request_debug(flow, delay)
        self._request_complete(flow)

    async def _request_debug(self, flow, delay):
        if delay:
            await asyncio.sleep(delay)
        await self._breakpoint(flow, "request")
        self._request_complete(flow)

    def _request_complete(self, flow):
        self._release_breakpoint_buffer((flow.id, "request"))
        self._capture_buffered(flow, "request")
        if self._records(flow):
            self._complete(flow, "request")
            self._emit("update", flow)

    def response(self, flow):
        self._prepare_rewrites(flow, "response")
        self._apply_json_rewrites(flow, "response")
        if flow.metadata.get("capture_break_response"):
            return self._response_debug(flow)
        self._response_complete(flow)

    async def _response_debug(self, flow):
        await self._breakpoint(flow, "response")
        self._response_complete(flow)

    def _response_complete(self, flow):
        self._release_breakpoint_buffer((flow.id, "response"))
        self._capture_buffered(flow, "response")
        if self._records(flow):
            self._complete(flow, "response")
            self._emit("response", flow)
            self._release(flow)

    def _capture_buffered(self, flow, stage):
        if not self._records(flow):
            return
        if not flow.metadata.get("capture_break_" + stage) and not flow.metadata.get("capture_local") and not flow.metadata.get("rewrite_buffered_" + stage):
            return
        message = getattr(flow, stage)
        if message is None or message.raw_content is None or "capture_" + stage in flow.metadata:
            return
        collector = BodyCollector(message.headers.get("content-encoding", ""), budget=self.body_budget)
        for start in range(0, len(message.raw_content), 65536):
            collector(message.raw_content[start:start + 65536])
        collector(b"")
        flow.metadata["capture_" + stage] = collector

    async def _breakpoint(self, flow, stage):
        if not flow.metadata.get("capture_break_" + stage):
            return
        if getattr(flow, stage).raw_content is None or len(getattr(flow, stage).raw_content) > MAX_BODY:
            self.writer.submit({"type":"debugWarning", "message":"已跳过断点：正文超过 1 MiB，已直接转发"})
            return
        if not self.command_directory or len(self.pending_breakpoints) >= 32:
            self.writer.submit({"type":"debugWarning", "message":"断点已继续：命令通道不可用，或等待处理的断点已达到 32 个上限"})
            return
        identifier = str(uuid.uuid4())
        path = self.command_directory / (identifier + ".json")
        previous = flow.metadata.get("capture_paused", False)
        flow.metadata["capture_paused"] = True
        self._capture_buffered(flow, stage)
        if self._emit("breakpoint", flow, breakpointID=identifier, breakpointStage=stage) is False:
            flow.metadata["capture_paused"] = previous
            self.writer.submit({"type":"debugWarning", "message":"断点通知无法送达，已自动继续。"})
            return
        self.pending_breakpoints.add(identifier)
        deadline = time.monotonic() + self.breakpoint_timeout
        message = "断点已继续"
        try:
            while time.monotonic() < deadline:
                if getattr(self.writer, "closed", False):
                    flow.metadata["capture_paused"] = previous
                    message = "引擎输出已断开，断点已自动继续"
                    break
                if flow.error:
                    message = "暂停期间连接已关闭"
                    break
                if path.exists():
                    try:
                        import stat
                        descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
                        with os.fdopen(descriptor, "rb") as source:
                            if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                                raise ValueError("命令必须是普通文件")
                            raw = source.read(4 * MAX_BODY + 1)
                        if len(raw) > 4 * MAX_BODY:
                            raise ValueError("命令文件超过 4 MiB")
                        command = json.loads(raw)
                        self._apply_command(flow, stage, command)
                        break
                    except (OSError, ValueError, KeyError, TypeError) as error:
                        if self.writer.submit({"type":"breakpointError", "breakpointID":identifier, "message":"断点操作被拒绝：" + str(error)}) is False:
                            message = "断点通知过载，已自动继续"
                            break
                    finally:
                        path.unlink(missing_ok=True)
                await asyncio.sleep(.05)
            else:
                message = "断点等待超过 120 秒，已自动继续"
                self.writer.submit({"type":"debugWarning", "message":message})
        finally:
            self.pending_breakpoints.discard(identifier)
            path.unlink(missing_ok=True)
            self.writer.submit({"type":"breakpointEnd", "breakpointID":identifier, "message":message})

    @staticmethod
    def _apply_command(flow, stage, command):
        if not isinstance(command, dict) or command.get("action") not in ("continue", "abort"):
            raise ValueError("未知的断点操作")
        if set(command) - {"action", stage}:
            raise ValueError("只能修改当前暂停阶段的内容")
        if command["action"] == "abort" and stage in command:
            raise ValueError("终止操作不能包含修改内容")
        if command["action"] == "abort":
            flow.kill()
            return
        edit = command.get(stage)
        if edit is None:
            return
        if not isinstance(edit, dict):
            raise ValueError("断点修改内容无效")
        original = getattr(flow, stage)
        candidate = original.copy()
        if "headers" in edit:
            rows = edit["headers"]
            if not isinstance(rows, list) or len(rows) > 256:
                raise ValueError("请求头或响应头无效")
            fields = []
            header_bytes = 0
            for row in rows:
                name, value = row["name"], row["value"]
                if not isinstance(name, str) or not isinstance(value, str) or not name or any(c in name for c in " :\r\n\0") or any((ord(c) < 32 and c != "\t") or ord(c) == 127 for c in value):
                    raise ValueError("头字段无效")
                if not all(c.isalnum() or c in "!#$%&'*+-.^_`|~" for c in name):
                    raise ValueError("头字段名称无效")
                field = (name.encode("ascii"), value.encode("latin1"))
                header_bytes += sum(map(len, field))
                if header_bytes > 128 * 1024:
                    raise ValueError("头字段总大小超过 128 KiB")
                fields.append(field)
            candidate.headers = http.Headers(fields)
        if stage == "request":
            if "method" in edit:
                method = edit["method"]
                if not isinstance(method, str) or not method or not method.isascii() or not all(c.isalnum() or c in "!#$%&'*+-.^_`|~" for c in method):
                    raise ValueError("HTTP 方法无效")
                candidate.method = method
            if "url" in edit:
                value = edit["url"]
                if not isinstance(value, str) or len(value) > 16384 or not value.isascii() or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in value):
                    raise ValueError("修改后的 URL 必须使用 ASCII 字符、不含空白，且不超过 16384 个字符")
                parsed = urlsplit(value)
                if parsed.scheme not in ("http", "https") or not parsed.hostname or "*" in parsed.hostname or parsed.username is not None or parsed.password is not None or parsed.fragment:
                    raise ValueError("修改后的 URL 必须包含 HTTP(S) 主机，且不能包含凭证或片段")
                if parsed.netloc.endswith(":") or (parsed.port is not None and not 1 <= parsed.port <= 65535):
                    raise ValueError("修改后的 URL 端口无效")
                edited_host = candidate.host_header if "headers" in edit and "host" in candidate.headers else None
                candidate.url = value
                candidate.host_header = edited_host if edited_host is not None else parsed.netloc
        elif "statusCode" in edit:
            status = edit["statusCode"]
            if type(status) is not int or not 200 <= status <= 599:
                raise ValueError("响应状态码无效")
            candidate.status_code = status
            candidate.reason = http.status_codes.RESPONSES.get(status, "")
        if "bodyBase64" in edit:
            collector = flow.metadata.get("capture_" + stage)
            if len(original.raw_content or b"") > MAX_BODY or (collector and (collector.size > MAX_BODY or collector.reason)):
                raise ValueError("正文已截断或超过 1 MiB，无法替换；可以直接继续")
            encoded = edit["bodyBase64"]
            if not isinstance(encoded, str) or len(encoded) > 1400000:
                raise ValueError("修改后的正文超过 1 MiB")
            body = base64.b64decode(encoded, validate=True)
            if len(body) > MAX_BODY:
                raise ValueError("修改后的正文超过 1 MiB")
            # Editor bytes represent the decoded body. Never retain stale compression
            # and transfer framing metadata after replacement.
            candidate.headers.pop("content-encoding", None)
            candidate.headers.pop("transfer-encoding", None)
            candidate.content = body
        elif "headers" in edit:
            # Preserve framing for the unchanged wire body.
            for name in ("content-encoding", "transfer-encoding", "content-length"):
                candidate.headers.pop(name, None)
                if name in original.headers:
                    candidate.headers[name] = original.headers[name]
        if stage == "response" and candidate.status_code in (204, 205, 304):
            candidate.raw_content = b""
            candidate.headers.pop("transfer-encoding", None)
            candidate.headers.pop("content-encoding", None)
            candidate.headers.pop("content-length", None)
        setattr(flow, stage, candidate)
        previous = flow.metadata.pop("capture_" + stage, None)
        if previous:
            previous.release()
        if stage == "request" and candidate.url != original.url:
            flow.metadata["capture_mapped_url"] = candidate.url

    def error(self, flow):
        self._release_breakpoint_buffer((flow.id, "request"))
        self._release_breakpoint_buffer((flow.id, "response"))
        if self._records(flow):
            self._complete(flow, "request", interrupted=True)
            self._complete(flow, "response", interrupted=True)
            self._emit("error", flow)
            self._release(flow)

    def tls_failed_client(self, data):
        self._report_tls_failure(data, "客户端 TLS")

    def tls_failed_server(self, data):
        self._report_tls_failure(data, "上游 TLS")

    def _report_tls_failure(self, data, stage):
        address = data.context.server.address
        if not address:
            return
        host, port = address
        authority = f"[{host}]" if ":" in host else host
        if host == "mitm.it" or not self.settings.current.records(f"https://{authority}:{port}/"):
            return
        reason = str(data.conn.error or "握手未完成")[:240]
        self.writer.submit({"type": "connectionDiagnostic", "message": f"{authority}:{port} · {stage} · {reason}"})

    def tcp_start(self, flow):
        mode = flow.client_conn.proxy_mode
        if getattr(mode, 'scheme', None) not in ('tcp', 'tls') or not str(mode.full_spec).startswith('reverse:'):
            return
        host, port = mode.address
        scheme = 'mqtts' if mode.scheme == 'tls' else 'mqtt'
        address = f'[{host}]' if ':' in host else host
        url = f'{scheme}://{address}:{port}/'
        if not self.settings.get().records(url):
            flow.metadata['skip_native_mqtt'] = True
            return
        row = dict(id=flow.id, url=url, host=host, port=port, scheme=scheme, method='MQTT', path='/',
                   httpVersion='TLS' if scheme == 'mqtts' else 'TCP', startedAt=time.time(), requestHeaders=[],
                   responseHeaders=[], webSocket=dict(state='open', subprotocol='mqtt'))
        flow.metadata['native_mqtt'] = row
        if len(self.mqtt_decoders) < MAX_MQTT_CONNECTIONS:
            decoder = MQTTDecoder()
            flow.metadata['capture_mqtt'] = decoder
            self.mqtt_decoders[flow.id] = decoder
        self.writer.submit({'type': 'request', 'flow': row})

    def tcp_message(self, flow):
        if flow.metadata.get('skip_native_mqtt'):
            flow.messages.clear()
            return
        if 'native_mqtt' not in flow.metadata or not flow.messages:
            return
        message = flow.messages[-1]
        flow.messages.clear()
        data = message.content
        decoder = flow.metadata.get('capture_mqtt')
        packets = decoder.feed(data, message.from_client) if decoder else [{'packetType': 'LIMIT', 'error': 'MQTT decoder limit'}]
        sequence = flow.metadata.get('capture_ws_sequence', 0) + 1
        flow.metadata['capture_ws_sequence'] = sequence
        item = dict(id=f'{flow.id}:{sequence}', timestamp=message.timestamp, fromClient=message.from_client,
                    kind='binary', byteCount=len(data), truncated=len(data) > MAX_SOCKET_MESSAGE, mqtt=packets,
                    base64=base64.b64encode(data[:MAX_SOCKET_MESSAGE]).decode('ascii'))
        self.writer.submit(dict(type='webSocketMessage', flowID=flow.id, socketMessage=item))

    def tcp_end(self, flow):
        row = flow.metadata.pop('native_mqtt', None)
        if row is None:
            return
        self.mqtt_decoders.pop(flow.id, None)
        flow.metadata.pop('capture_mqtt', None)
        ended = time.time()
        final = dict(row, endedAt=ended, webSocket=dict(state='closed', subprotocol='mqtt', endedAt=ended))
        if flow.error:
            final['error'] = flow.error.msg
        self.writer.submit(dict(type='update', flow=final))

    def tcp_error(self, flow):
        self.tcp_end(flow)

    def websocket_start(self, flow):
        protocol = flow.response.headers.get("sec-websocket-protocol", "").strip().lower()
        flow.metadata["capture_websocket"] = {"state": "open", "subprotocol": protocol or None}
        if self._records(flow):
            self.active_sockets[flow.id] = flow
        flow.metadata["capture_ws_sequence"] = 0
        if self._records(flow) and protocol in ("mqtt", "mqttv3.1", "mqttv3.1.1"):
            if len(self.mqtt_decoders) < MAX_MQTT_CONNECTIONS:
                decoder = MQTTDecoder()
                flow.metadata["capture_mqtt"] = decoder
                self.mqtt_decoders[flow.id] = decoder
            else:
                flow.metadata["capture_mqtt_limit"] = True
        if self._records(flow):
            self._emit("update", flow)

    def websocket_message(self, flow):
        if not flow.websocket or not flow.websocket.messages:
            return
        message = flow.websocket.messages[-1]
        if self._records(flow):
            sequence = flow.metadata.get("capture_ws_sequence", 0) + 1
            flow.metadata["capture_ws_sequence"] = sequence
            content = message.content
            sample = content[:MAX_SOCKET_MESSAGE]
            is_text = int(message.type) == 1
            item = {"id": flow.id + ":" + str(sequence), "timestamp": message.timestamp,
                    "fromClient": message.from_client, "kind": "text" if is_text else "binary",
                    "byteCount": len(content), "truncated": len(content) > len(sample)}
            if is_text:
                item["text"] = sample.decode("utf-8", errors="ignore")
            else:
                item["base64"] = base64.b64encode(sample).decode("ascii")
            decoder = flow.metadata.get("capture_mqtt")
            if decoder is not None:
                item["mqtt"] = decoder.feed(content, message.from_client)
            elif flow.metadata.pop("capture_mqtt_limit", False):
                item["mqtt"] = [{"packetType": "LIMIT", "error": f"MQTT inspection limited to {MAX_MQTT_CONNECTIONS} active connections; raw WebSocket capture continues"}]
            self.writer.submit({"type": "webSocketMessage", "flowID": flow.id, "socketMessage": item})
        # mitmproxy 12.3.1 keeps the current message in a local variable while
        # yielding this hook, then forwards that object's content. Removing list
        # history does not modify the message or prevent its forwarding.
        flow.websocket.messages.clear()

    def websocket_end(self, flow):
        self.active_sockets.pop(flow.id, None)
        if flow.websocket is None:
            return
        flow.metadata["capture_websocket"] = {
            "state": "closed", "subprotocol": flow.response.headers.get("sec-websocket-protocol"),
            "closeCode": flow.websocket.close_code, "closeReason": flow.websocket.close_reason,
            "endedAt": flow.websocket.timestamp_end,
        }
        flow.metadata.pop("capture_mqtt", None)
        self.mqtt_decoders.pop(flow.id, None)
        flow.websocket.messages.clear()
        if self._records(flow):
            self._emit("update", flow)

    @staticmethod
    def _release(flow):
        for side in ("request", "response"):
            collector = flow.metadata.get("capture_" + side)
            if collector:
                collector.release()
                collector.on_progress = None

    @staticmethod
    def _records(flow):
        return flow.metadata.get("capture_record", not _certificate(flow))

    def _complete(self, flow, side, interrupted=False):
        collector = flow.metadata.get("capture_" + side)
        if collector and not collector.complete:
            collector(b"")
            if interrupted and collector.reason is None:
                collector.reason = "interruptedBody"

    def _emit(self, kind, flow=None, **extra):
        event = {"type": kind, **extra}
        if flow is not None:
            request, response = flow.request, flow.response
            response_collector = flow.metadata.get("capture_response")
            finished = response.timestamp_end if response and (response_collector is None or response_collector.complete) else None
            if flow.error:
                finished = flow.error.timestamp
            event["flow"] = {
                "id": flow.id, "url": request.pretty_url, "method": request.method,
                "scheme": request.scheme, "host": request.host, "path": request.path,
                "port": request.port, "httpVersion": request.http_version,
                "startedAt": request.timestamp_start, "endedAt": finished,
                "statusCode": response.status_code if response else None,
                "reason": response.reason if response else None,
                "requestHeaders": _headers(request.headers),
                "responseHeaders": _headers(response.headers) if response else [],
                "requestBody": _body(request, flow.metadata.get("capture_request")),
                "responseBody": _body(response, flow.metadata.get("capture_response")),
                "error": flow.error.msg if flow.error else None,
                "mappedURL": flow.metadata.get("capture_mapped_url"),
                "ruleHits": [label for key, label in (("capture_local", "mock"), ("capture_rewritten", "rewrite"),
                                                       ("capture_paused", "breakpoint")) if flow.metadata.get(key)],

            }
            # Buffered uploads have no collector until the breakpoint or JSON rewrite runs.
            if (event["flow"]["requestBody"] is None and
                    (flow.metadata.get("capture_break_request") or flow.metadata.get("rewrite_buffered_request"))):
                reason = "interruptedBody" if kind in ("error", "response") else "streamInProgress"
                event["flow"]["requestBody"] = dict(byteCount=0, truncated=True, truncationReason=reason,
                                                     mimeType=request.headers.get("content-type", ""))
            if "capture_websocket" in flow.metadata or request.headers.get("upgrade", "").lower() == "websocket":
                client = getattr(flow, "client_conn", None)
                server = getattr(flow, "server_conn", None)
                event["flow"]["socketDiagnostics"] = {
                    "clientConnected": getattr(client, "timestamp_start", None),
                    "clientTLS": getattr(client, "timestamp_tls_setup", None),
                    "serverConnected": getattr(server, "timestamp_tcp_setup", None),
                    "serverTLS": getattr(server, "timestamp_tls_setup", None),
                    "responseAt": getattr(response, "timestamp_start", None),
                }
            event["flow"].update(flow.metadata.get("capture_original", {}))

            if "capture_websocket" in flow.metadata:
                event["flow"]["webSocket"] = flow.metadata["capture_websocket"]
                event["flow"]["endedAt"] = flow.metadata["capture_websocket"].get("endedAt")
        return self.writer.submit(event)


class BodyCollector:
    """Forward bytes unchanged; retain a bounded decoded prefix and decoded length."""
    def __init__(self, encoding, on_progress=None, budget=None):
        self.sample = bytearray()
        self.size = 0
        self.raw_sample = bytearray()
        self.raw_size = 0
        self.failed = False
        self.reason = None
        self.complete = False
        self.on_progress = on_progress
        self.last_progress = None
        self.last_progress_size = 0
        self.pending_progress = None
        self.budget = budget if budget is not None else BodyBudget()
        self.retained = 0
        self.released = False
        encoding = encoding.lower().strip()
        self.encoding = encoding
        self.binary = encoding not in ("", "identity", "gzip", "deflate", "br", "zstd")
        self.decoder = zlib.decompressobj(31 if encoding == "gzip" else 15) if encoding in ("gzip", "deflate") else None
        self.brotli = brotli.Decompressor() if encoding == "br" else None
        self.zstd = zstd.ZstdDecompressor() if encoding == "zstd" else None
        if not (self.decoder or self.brotli or self.zstd):
            self.raw_sample = self.sample

    def release(self, reason=None):
        if reason:
            self.reason = reason
        self.budget.forget(self)
        self.sample.clear()
        self.raw_sample.clear()
        self.released = True

    def __del__(self):
        self.budget.forget(self)

    def _append(self, destination, data):
        amount = min(len(data), MAX_BODY - len(destination))
        if amount > 0 and self.budget.reserve(self, amount):
            destination.extend(data[:amount])

    def retain(self, decoded):
        self.size += len(decoded)
        self._append(self.sample, decoded)

    def publish_progress(self):
        self.pending_progress = None
        if not self.complete:
            self.last_progress = time.monotonic()
            self.last_progress_size = self.size
            self.on_progress()

    def __call__(self, chunk):
        self.raw_size += len(chunk)
        if self.failed or self.raw_sample is not self.sample:
            self._append(self.raw_sample, chunk)
        try:
            if self.failed:
                pass
            elif self.decoder:
                pending = chunk
                while pending:
                    if self.decoder.eof:
                        if self.encoding != "gzip":
                            raise zlib.error("Trailing data after deflate stream")
                        self.decoder = zlib.decompressobj(31)
                    self.retain(self.decoder.decompress(pending, 65536))
                    pending = self.decoder.unused_data if self.decoder.eof else self.decoder.unconsumed_tail
            elif self.brotli:
                decoded = self.brotli.process(chunk, output_buffer_limit=65536)
                self.retain(decoded)
                while decoded and not self.brotli.is_finished():
                    decoded = self.brotli.process(b"", output_buffer_limit=65536)
                    self.retain(decoded)
            elif self.zstd:
                pending = chunk
                while pending:
                    if self.zstd.eof:
                        self.zstd = zstd.ZstdDecompressor()
                    self.retain(self.zstd.decompress(pending, max_length=65536))
                    while not self.zstd.eof and not self.zstd.needs_input:
                        self.retain(self.zstd.decompress(b"", max_length=65536))
                    pending = self.zstd.unused_data if self.zstd.eof else b""
            else:
                self.retain(chunk)
        except (zlib.error, brotli.error, zstd.ZstdError, EOFError):
            # Capture failures must never prevent forwarding the original network bytes.
            self.failed = self.binary = True
            if not self.released:
                self.reason = "invalidEncoding"
        if not chunk:
            self.complete = True
            if self.pending_progress:
                self.pending_progress.cancel()
                self.pending_progress = None
            ended = (self.decoder.eof if self.decoder else
                     self.brotli.is_finished() if self.brotli else
                     self.zstd.eof if self.zstd else True)
            # HTTP messages with no wire body need no compressed stream, e.g. HEAD/304.
            if self.raw_size and not ended and not self.failed:
                self.failed = self.binary = True
                if not self.released:
                    self.reason = "incompleteEncoding"
        if self.failed:
            self.size = self.raw_size
            if self.sample is not self.raw_sample:
                discarded = len(self.sample)
                self.sample.clear()
                self.budget.used -= discarded
                self.retained -= discarded
            self.sample = self.raw_sample
        if chunk and self.size and self.on_progress:
            now = time.monotonic()
            # No serialization/copying per chunk. After the sample limit, progress
            # counts grow geometrically so giant streams do not repeat 1 MiB forever.
            growth = max(65536, self.last_progress_size // 4)
            if self.last_progress is None:
                self.publish_progress()
            elif self.size <= MAX_BODY or self.size - self.last_progress_size >= growth:
                if now - self.last_progress >= 0.2:
                    if self.pending_progress:
                        self.pending_progress.cancel()
                    self.publish_progress()
                elif self.pending_progress is None:
                    try:
                        loop = asyncio.get_running_loop()
                    except RuntimeError:
                        # Pure synchronous collectors have no scheduler; the final
                        # request/response hook still emits their complete snapshot.
                        pass
                    else:
                        self.pending_progress = loop.call_later(
                            0.2 - (now - self.last_progress), self.publish_progress)
        return chunk


class RewriteBodyCollector(BodyCollector):
    def retain(self, decoded):
        if self.size + len(decoded) > MAX_BODY:
            raise ValueError("解压后的正文超过 1 MiB")
        super().retain(decoded)


addons = [CaptureAddon()]
