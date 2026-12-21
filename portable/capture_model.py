"""Bounded presentation state for the Windows and Linux desktop client."""
from collections import OrderedDict, deque
from sys import getsizeof
from threading import Lock

FLOW_EVENTS = {"request", "response", "update", "error"}
DATA_EVENTS = FLOW_EVENTS | {"webSocketMessage"}
NOTICE_EVENTS = {"runtimeState", "captureWarning", "debugWarning", "connectionDiagnostic"}
MAX_CONNECTION_BYTES = 16 << 20
END_LABELS = {'stopped': '抓包已停止', 'failed': '抓包引擎已退出', 'snapshot': '离线快照', 'paused': '暂停录制期间结束'}


def paused_terminal(event):
    """Only retain enough information to finish a row that was already visible."""
    if event.get('type') not in ('update', 'error', 'response'):
        return None
    flow = event.get('flow') or {}
    socket = flow.get('webSocket') or {}
    if socket and socket.get('state') != 'closed':
        return None
    if not socket and event['type'] == 'update' and flow.get('endedAt') is None and not flow.get('error'):
        return None
    terminal = {k: flow[k] for k in ('id', 'statusCode', 'endedAt') if flow.get(k) is not None}
    if socket:
        terminal['webSocket'] = {k: socket[k] for k in ('state', 'closeCode', 'endedAt') if socket.get(k) is not None}
    if event['type'] == 'error' or flow.get('error'):
        terminal['error'] = '暂停录制期间发生网络错误'
    return dict(type=event['type'], paused=True, flow=terminal)


def finished_flow(flow, reason, terminal=None):
    socket = flow.get('webSocket')
    if socket:
        if socket.get('state') != 'open' or (terminal is not None and not terminal.get('webSocket')):
            return None
    elif flow.get('endedAt') is not None or flow.get('error') or flow.get('captureEndReason'):
        return None
    result = dict(flow, captureEndReason=reason)
    if socket:
        result['webSocket'] = dict(socket, state='closed')
    if terminal is not None:
        for key in ('statusCode', 'endedAt', 'error'):
            if key in terminal:
                result[key] = terminal[key]
        if terminal.get('webSocket'):
            result['webSocket'] = {**(socket or {}), **terminal['webSocket']}
    for side in ('requestBody', 'responseBody'):
        body = result.get(side) or {}
        if body.get('truncationReason') == 'streamInProgress':
            result[side] = dict(body, truncated=True, truncationReason='interruptedBody')
    return result


def retained_message_bytes(message):
    """Session v1 per-connection accounting, shared with SocketMessage.retainedBytes."""
    size = 64 + sum(len((message.get(k) or '').encode()) for k in ('id', 'kind', 'text', 'base64'))
    size += len(((message.get('annotation') or {}).get('note') or '').encode())
    for packet in message.get('mqtt') or ():
        size += 32 + sum(len((packet.get(k) or '').encode())
                         for k in ('packetType', 'topic', 'payloadText', 'payloadBase64', 'error'))
        size += sum(len(topic.encode()) for topic in packet.get('topics') or ())
    return size


def memory_size(value):
    # Capture events consist only of deserialized JSON, with no object cycles.
    size = getsizeof(value)
    if isinstance(value, dict):
        return size + sum(getsizeof(k) + memory_size(v) for k, v in value.items())
    if isinstance(value, list):
        return size + sum(memory_size(v) for v in value)
    return size


class EventInbox:
    """The proxy reader never blocks on a slow UI; preserve the latest runtime state."""
    def __init__(self, budget=16 * 1024 * 1024, capacity=512):
        self.budget = budget
        self.capacity = capacity
        self.lock = Lock()
        self.items = deque()
        self.bytes = 0
        self.dropped = 0
        self.runtime_state = None
        self.paused = False

    def set_paused(self, paused):
        with self.lock:
            self.paused = paused

    def put(self, event):
        kind = event.get("type")
        if kind == "runtimeState":
            with self.lock:
                self.runtime_state = event
            return
        if kind not in DATA_EVENTS | NOTICE_EVENTS:
            return
        # The user may resume before the next Tk poll. Never queue paused payloads.
        with self.lock:
            paused = self.paused
        if paused and kind in DATA_EVENTS:
            event = paused_terminal(event)
            if event is None:
                return
        size = memory_size(event)
        with self.lock:
            if len(self.items) >= self.capacity or self.bytes + size > self.budget:
                self.dropped += 1
            else:
                self.items.append((event, size))
                self.bytes += size

    def drain(self, limit=64):
        with self.lock:
            batch = []
            for _ in range(min(limit, len(self.items))):
                event, size = self.items.popleft()
                self.bytes -= size
                batch.append((event, size))
            if self.runtime_state is not None and (
                    not self.items or self.runtime_state['state'] not in ('stopped', 'failed')):
                batch.append((self.runtime_state, 0))
                self.runtime_state = None
            lost, self.dropped = self.dropped, 0
            return batch, lost

    def clear_messages(self, key):
        with self.lock:
            keep = deque()
            for event, size in self.items:
                if event.get("type") == "webSocketMessage" and event.get("flowID") == key:
                    self.bytes -= size
                else:
                    keep.append((event, size))
            self.items = keep

    def clear(self):
        with self.lock:
            self.items.clear()
            self.bytes = self.dropped = 0


class CaptureModel:
    def __init__(self, max_flows=5000, budget=96 * 1024 * 1024, max_messages=2000, per_flow=8 * 1024 * 1024):
        self.max_flows = max_flows
        self.max_messages = max_messages
        self.per_flow = per_flow
        self.budget = budget
        self.clear()

    def clear(self):
        self.flows = OrderedDict()
        self.messages = {}
        self.sizes = {}
        self.message_sizes = {}
        self.connection_bytes = {}
        self.bytes = 0
        self.lost_connections = self.evictions = self.dropped = 0
        self.favorites = set()
        self.drops = {}

    def keep_favorites(self):
        for key in list(self.flows):
            if key not in self.favorites:
                del self.flows[key]
                self.bytes -= self.sizes.pop(key)
                self.clear_messages(key)

    def clear_messages(self, key):
        self.bytes -= self.message_sizes.pop(key, 0)
        self.connection_bytes.pop(key, None)
        self.drops.pop(key, None)
        self.messages.pop(key, None)

    def apply_paused(self, event):
        event = paused_terminal(event)
        if not event:
            return None, []
        terminal = event['flow']
        old = self.flows.get(terminal.get('id'))
        updated = old and finished_flow(old, 'paused', terminal)
        if not updated:
            return None, []
        return self.apply(dict(type='update', flow=updated), memory_size(updated))

    def finish_capture(self, reason):
        changed, evictions = [], []
        for key in list(self.flows):
            old = self.flows.get(key)
            updated = old and finished_flow(old, reason)
            if updated:
                _, removed = self.apply(dict(type='update', flow=updated), memory_size(updated))
                changed.append(key)
                evictions.extend(removed)
        return changed, evictions

    def apply(self, event, size):
        """Return the affected ID and any evictions. Updates never resurrect cleared flows."""
        kind = event.get("type")
        evicted = []
        if kind == "webSocketMessage":
            key = event.get("flowID")
            message = event.get("socketMessage")
            if key not in self.flows or not isinstance(message, dict):
                return None, evicted
            queue = self.messages.setdefault(key, deque())
            queue.append((message, size))
            # Only the overall budget counts interpreter and container overhead.
            retained = self.connection_bytes.get(key, 0) + retained_message_bytes(message)
            total = self.message_sizes.get(key, 0) + size
            self.bytes += size
            while queue and (len(queue) > self.max_messages or retained > self.per_flow):
                self.dropped += 1
                self.drops[key] = self.drops.get(key, 0) + 1
                old, removed = queue.popleft()
                retained -= retained_message_bytes(old)
                total -= removed
                self.bytes -= removed
            self.message_sizes[key] = total
            self.connection_bytes[key] = retained
        elif kind in FLOW_EVENTS:
            flow = event.get("flow")
            if not isinstance(flow, dict) or not flow.get("id"):
                return None, evicted
            key = flow["id"]
            if kind != "request" and key not in self.flows:
                return None, evicted
            self.bytes += size - self.sizes.get(key, 0)
            if key in self.flows and self.flows[key].get('annotation'):
                flow = dict(flow, annotation=self.flows[key]['annotation'])
            self.flows[key] = flow
            self.sizes[key] = size
        else:
            return None, evicted
        while self.flows and (len(self.flows) > self.max_flows or self.bytes > self.budget):
            def live(k):
                return (self.flows[k].get('webSocket') or {}).get('state') == 'open'

            def pinned(k):
                return (self.flows[k].get('annotation') or {}).get('isPinned')

            oldest = next((k for k in self.flows if k not in self.favorites and not pinned(k) and not live(k)), None)
            if oldest is None:
                oldest = next((k for k in self.flows if not live(k) and not pinned(k)), None)
            if oldest is None:
                oldest = next((k for k in self.flows if not pinned(k)), next(iter(self.flows)))
            self.lost_connections += int(live(oldest))
            self.evictions += 1
            self.favorites.discard(oldest)
            del self.flows[oldest]
            self.bytes -= self.sizes.pop(oldest)
            self.clear_messages(oldest)
            evicted.append(oldest)
        return key, evicted
