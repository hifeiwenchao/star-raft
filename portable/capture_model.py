"""Bounded presentation state for the Windows and Linux desktop client."""
from collections import OrderedDict, deque
from sys import getsizeof
from threading import Lock

FLOW_EVENTS = {"request", "response", "update", "error"}
DATA_EVENTS = FLOW_EVENTS | {"webSocketMessage"}
NOTICE_EVENTS = {"runtimeState", "captureWarning", "debugWarning", "connectionDiagnostic"}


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

    def put(self, event):
        kind = event.get("type")
        if kind == "runtimeState":
            with self.lock:
                self.runtime_state = event
            return
        if kind not in DATA_EVENTS | NOTICE_EVENTS:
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
            if self.runtime_state is not None:
                batch.append((self.runtime_state, 0))
                self.runtime_state = None
            lost, self.dropped = self.dropped, 0
            return batch, lost

    def keep_favorites(self):
        for key in list(self.flows):
            if key not in self.favorites:
                del self.flows[key]
                self.bytes -= self.sizes.pop(key)
                self.clear_messages(key)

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
        self.drops.pop(key, None)
        self.messages.pop(key, None)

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
            total = self.message_sizes.get(key, 0) + size
            self.bytes += size
            while queue and (len(queue) > self.max_messages or total > self.per_flow):
                self.dropped += 1
                self.drops[key] = self.drops.get(key, 0) + 1
                _, removed = queue.popleft()
                total -= removed
                self.bytes -= removed
            self.message_sizes[key] = total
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
