"""Bounded live metrics and a single background JSONL writer."""
import json
import os
import queue
import threading
import time
import uuid
from portable.filters import topic_matches


class Journal:
    def __init__(self, directory, limit=100 << 20, quota=2 << 30):
        self.directory = directory
        self.limit = min(limit, quota)
        self.quota = quota
        self.pending = queue.Queue(128)
        self.error = ''
        self.worker = None
        self.pattern = ''

    def files(self):
        return sorted((p for p in self.directory.glob('frames-*.jsonl') if not p.is_symlink() and p.is_file()), reverse=True)

    def start(self, pattern):
        self.pattern = pattern
        self.error = ''
        self.worker = threading.Thread(target=self.write, daemon=True)
        self.worker.start()

    def stop(self):
        if self.worker:
            while self.worker.is_alive():
                try:
                    self.pending.put(None, timeout=0.1)
                    break
                except queue.Full:
                    continue
            self.worker.join()
            self.worker = None
            self.pending = queue.Queue(128)

    def add(self, key, message):
        if not self.worker or self.error:
            return
        if self.pattern and not any(topic_matches(topic, self.pattern) for p in message.get('mqtt') or []
                                    for topic in [p.get('topic'), *(p.get('topics') or [])] if topic is not None):
            return
        try:
            self.pending.put_nowait(dict(flowID=key, message=message))
        except queue.Full:
            self.error = '磁盘队列已满，录制已中断。'

    def rotate(self, now):
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        reserved = self.limit
        for path in self.files():
            info = path.stat()
            if now - info.st_mtime >= 7 * 86400 or reserved + info.st_size > self.quota:
                path.unlink()
            else:
                reserved += info.st_size
        path = self.directory / f'frames-{int(now*1000)}-{uuid.uuid4()}.jsonl'
        return open(path, 'xb', buffering=0, opener=lambda name, flags: os.open(name, flags, 0o600))

    def write(self):
        handle = None
        try:
            while (record := self.pending.get()) is not None:
                data = (json.dumps(record, ensure_ascii=False, separators=(',', ':')) + '\n').encode()
                if len(data) > self.limit:
                    raise ValueError('单帧超过分卷大小')
                now = time.time()
                if handle is None or now - started >= 3600 or handle.tell() + len(data) > self.limit:
                    if handle:
                        handle.close()
                    handle = self.rotate(now)
                    started = now
                if handle.write(data) != len(data):
                    raise OSError('消息写入不完整')
        except (OSError, ValueError, TypeError) as exc:
            self.error = f'录制失败，{exc}'
        finally:
            if handle:
                handle.close()

    @staticmethod
    def page(path, offset):
        rows = []
        with path.open('rb') as handle:
            handle.seek(offset)
            while len(rows) < 100 and handle.tell() - offset < 2 << 20:
                line = handle.readline(4 << 20)
                if not line or not line.endswith(b'\n'):
                    break
                try:
                    rows.append(json.loads(line))
                except (ValueError, RecursionError):
                    continue
            return rows, handle.tell() if handle.tell() < path.stat().st_size else None


class Traffic:
    def __init__(self):
        self.count = self.size = self.peak = self.peak_bytes = 0
        self.buckets = {}

    def add(self, size, second):
        if second not in self.buckets:
            self.buckets = {s: v for s, v in self.buckets.items() if second - 60 < s <= second}
            self.buckets[second] = [0, 0]
        pair = self.buckets[second]
        pair[0] += 1
        pair[1] += size
        self.count += 1
        self.size += size
        self.peak = max(self.peak, pair[0])
        self.peak_bytes = max(self.peak_bytes, pair[1])

    def label(self, now):
        rate, size = self.buckets.get(now-1, (0, 0))
        points = [self.buckets.get(s, (0, 0))[0] for s in range(now-60, now)]
        high = max(points) or 1
        graph = ''.join(' ▁▂▃▄▅▆▇█'[v*8//high] for v in points).rstrip()
        return (f'{rate} 条/s · {size} B/s · 峰值 {self.peak} 条/s / {self.peak_bytes} B/s · '
                f'累计 {self.count} 条 / {self.size} B  {graph}')
