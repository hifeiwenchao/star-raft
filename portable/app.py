"""Star-Raft desktop client for Windows and Linux."""
import time
import csv
from portable.live import Journal, Traffic
from portable.live_ui import LiveTools, preview, replace_text, show_side
import io
import json
from pathlib import Path
from tkinter import simpledialog
from portable import session, telemetry
from portable.crash import CrashReporter
import shutil
import sys
import threading
import tkinter as tk
from datetime import datetime
from tkinter import filedialog, messagebox, ttk
from urllib.parse import urlsplit

from portable.capture_model import CaptureModel, END_LABELS, EventInbox
from portable.filters import field, matches, native_mqtt, packet_matches, packet_topics
from portable.mqtt_comparison import compare
from portable.runtime import CaptureRuntime
from portable.update_ui import UpdateMenu


def display_text(parent):
    frame = ttk.Frame(parent)
    view = tk.Text(frame, wrap="word", padx=10, pady=8, state="disabled", undo=False)
    scroll = ttk.Scrollbar(frame, command=view.yview)
    view.configure(yscrollcommand=scroll.set)
    scroll.pack(side="right", fill="y")
    view.pack(fill="both", expand=True)
    return frame, view


def url_parts(flow):
    url = flow.get("mappedURL") or flow.get("url", "")
    try:
        parsed = urlsplit(url)
        segments = [p for p in parsed.path.split("/", 24) if p]
        return (parsed.netloc or flow.get("host") or "未知域名",
                segments[:-1], (segments[-1] if segments else "/") + ("?" + parsed.query if parsed.query else ""))
    except ValueError:
        return flow.get("host") or "未知域名", [], url


class Desktop(LiveTools):
    def __init__(self, root, runtime_factory=CaptureRuntime):
        self.root = root
        root.title("星舟 · Star-Raft")
        root.geometry("1080x690")
        root.minsize(740, 440)
        self.inbox = EventInbox()
        self.runtime = runtime_factory(self.inbox.put)
        self.limits_path = self.runtime.certificate_path.parent.parent / 'limits.json'
        self.model = self.make_model()
        self.freeze = tk.BooleanVar()
        self.freeze.trace_add('write', lambda *_: self.inbox.set_paused(self.freeze.get()))
        self.recording = tk.BooleanVar()
        self.collapse = tk.BooleanVar()
        self.groups = {}
        self.traffic = {}
        self.rate = tk.StringVar()
        self.journal = Journal(self.limits_path.parent / 'Recordings')
        self.topic = tk.StringVar()
        self.field_path = tk.StringVar()
        self.publish = tk.BooleanVar()
        self.paused = tk.BooleanVar()
        self.shown_message = None
        self.snapshot = None
        self.nodes = {}
        self.folders = {}
        self.reverse_folders = {}
        self.flow_paths = {}
        self.message_items = {}
        self.active_flow = None
        self.mqtt_target = tk.StringVar()
        self.mqtt_port = tk.StringVar(value="11883")
        self.port = tk.StringVar(value="8080")
        self.lan = tk.BooleanVar(value=False)
        self.search = tk.StringVar()
        self.status = tk.StringVar(value="未启动")
        self.indicator = tk.StringVar()
        self.state = "stopped"
        self.closing = False
        self.lost = 0
        self.rebuild_timer = None
        self.build()
        self.updates = UpdateMenu(root, self.runtime.certificate_path.parent.parent)
        self.updates.menu.add_separator()
        self.updates.menu.add_command(label='意见反馈…', command=self.feedback)
        bar = root.nametowidget(str(root.cget('menu')))
        self.telemetry = telemetry.StartupReport(self.limits_path.parent)
        self.crashes = CrashReporter(self.limits_path.parent, self.updates.version)
        file_menu = tk.Menu(bar, tearoff=False)
        file_menu.add_command(label='打开会话…', command=self.open_session)
        file_menu.add_command(label='保存会话…', command=self.save_session)
        file_menu.add_command(label='加密保存会话…', command=lambda: self.save_session(True))
        file_menu.add_command(label='导出当前消息 JSON…', command=self.export_messages)
        file_menu.add_command(label='导出当前消息 CSV…', command=lambda: self.export_messages(True))
        file_menu.add_separator()
        file_menu.add_command(label="隐私与诊断…", command=self.privacy_settings)
        self.live_menu(bar)
        bar.insert_cascade(0, label='文件', menu=file_menu)
        self.protected = False
        self.baseline = None
        root.bind('<Control-s>', lambda _: self.save_session())
        root.bind('<Control-o>', lambda _: self.open_session())
        self.configure_state("stopped")
        root.protocol("WM_DELETE_WINDOW", self.close)
        root.after(40, self.poll)

    def feedback(self):
        from portable.feedback_ui import FeedbackPanel
        return FeedbackPanel(self.root)

    def ask_crash_permission(self):
        if self.closing or self.crashes.enabled or not self.crashes.current():
            return
        allowed = messagebox.askyesno(
            '崩溃与异常报告', '允许星舟发送崩溃与异常报告吗？',
            detail='发现未发送的报告。允许后将发送最近 7 天的有效报告和后续异常，帮助定位故障。'
                   '报告不含抓包内容、原始日志或文件路径。\n\n'
                   '拒绝会清除当前待发报告，30 天内不再询问。可随时在“隐私与诊断”中更改。',
            parent=self.root, default=messagebox.NO)
        try:
            self.crashes.set_enabled(allowed)
        except (OSError, ValueError):
            messagebox.showerror('隐私与诊断', '无法更新设置，请检查本机数据目录权限。', parent=self.root)

    def privacy_settings(self):
        window = tk.Toplevel(self.root)
        window.title('隐私与诊断')
        window.transient(self.root)
        window.grab_set()

        def note(text):
            ttk.Label(window, text=text, wraplength=440, justify='left').pack(fill='x', padx=20, pady=(0, 12))

        value = tk.BooleanVar(window, value=self.crashes.enabled)

        def toggle():
            try:
                self.crashes.set_enabled(value.get())
            except (OSError, ValueError):
                value.set(self.crashes.enabled)
                messagebox.showerror('隐私与诊断', '无法更新设置，请检查本机数据目录权限。', parent=window)

        ttk.Checkbutton(window, name='crashes', text='自动发送崩溃与异常报告', variable=value, command=toggle).pack(
            anchor='w', padx=18, pady=(16, 6))
        note('允许后会补发本机最近 7 天的有效报告。关闭会清除当前待发报告，30 天内不再询问。新报告仍在本机暂存，未经允许不会发送。')
        note('报告包括时间、异常类型、预设描述和模块，可能包含退出码和模块行号。服务端明细保留 30 天，问题汇总长期保留。')
        note('星舟每次启动时自动发送一次启动统计。事件明细保留 30 天，安装和每日活跃记录长期保留。')
        note('两项共用星舟的随机安装 ID，另附事件 ID、时间、应用标识、版本和系统类别。不会发送抓包内容、原始日志、账号或文件路径。')
        ttk.Button(window, text='完成', command=window.destroy).pack(anchor='e', padx=20, pady=(0, 16))
        window.bind('<Escape>', lambda _: window.destroy())
        return window

    def save_session(self, protect=False):
        if not self.model.flows:
            return
        password = None
        if protect or self.protected:
            password = simpledialog.askstring('会话密码', '至少 8 个字符，遗失后无法找回。', show='*', parent=self.root)
            if password is None:
                return
            if len(password) < 8 or password != simpledialog.askstring('确认密码', '再次输入密码', show='*', parent=self.root):
                self.status.set('请检查密码长度及两次输入是否一致。')
                return
        path = filedialog.asksaveasfilename(parent=self.root, title='保存会话（可能包含凭证）', defaultextension='.starraft')
        if not path:
            return
        try:
            session.write(path, session.encode(self.model, password))
            self.protected = bool(password)
            self.status.set('已保存会话')
        except (OSError, ValueError, TypeError) as error:
            messagebox.showerror('保存失败', str(error), parent=self.root)

    def open_session(self):
        if self.state not in ('stopped', 'failed'):
            self.status.set('请先停止抓包再打开会话。')
            return
        path = filedialog.askopenfilename(parent=self.root, filetypes=[('Star-Raft', '*.starraft')])
        if not path:
            return
        if self.model.flows and not messagebox.askokcancel('替换会话', '当前记录将被替换，是否继续？', parent=self.root):
            return
        try:
            with Path(path).open('rb') as handle:
                data = handle.read(session.LIMIT + len(session.MAGIC) + 45)
            protected = data.startswith(session.MAGIC)
            password = simpledialog.askstring('会话密码', '请输入密码', show='*', parent=self.root) if protected else None
            if protected and password is None:
                return
            restored = session.decode(data, password, limits=self.make_model())
        except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError, OverflowError) as error:
            messagebox.showerror('打开失败', str(error), parent=self.root)
            return
        self.clear()
        self.protected = protected
        self.model = restored
        self.search.set('')
        self.status.set('已打开会话。新连接使用配置的消息上限，清空全部后恢复原总容量。')

    def export_messages(self, as_csv=False):
        if not self.message_items:
            return
        path = filedialog.asksaveasfilename(parent=self.root, title='导出匹配的完整消息帧（可能含凭证）',
                                           defaultextension='.csv' if as_csv else '.json')
        if not path:
            return
        try:
            items = list(self.message_items.values())
            if as_csv:
                buffer = io.StringIO(newline='')
                writer = csv.writer(buffer)
                writer.writerow(['timestamp', 'direction', 'message'])
                for msg in items:
                    writer.writerow([msg['timestamp'], 'out' if msg['fromClient'] else 'in', json.dumps(msg, ensure_ascii=False)])
                content = buffer.getvalue()
            else:
                content = json.dumps(items, ensure_ascii=False, indent=2)
            session.write(path, content.encode('utf-8'))
            self.status.set(f'已导出 {len(items)} 个消息帧')
        except (OSError, ValueError) as error:
            messagebox.showerror('导出失败', str(error), parent=self.root)

    def make_model(self):
        try:
            rows, mib, count, per_flow = json.loads(self.limits_path.read_text(encoding='utf-8'))
            if all(type(n) is int for n in (rows, mib, count, per_flow)) and 100 <= rows <= 20000 and 4 <= mib <= 256 and 50 <= count <= 10000 and 1 <= per_flow <= min(mib, 16):
                return CaptureModel(rows, mib << 20, count, per_flow << 20)
        except (OSError, ValueError, TypeError, RecursionError):
            pass
        return CaptureModel()

    def limits(self):
        window = tk.Toplevel(self.root)
        window.title('性能与存储')
        m = self.make_model()
        if self.model.budget > m.budget or self.model.max_flows > m.max_flows:
            ttk.Label(window, text='为保留已打开的会话，当前请求数或总容量已临时提高。').pack(padx=16, pady=6)
        fields = []
        for label, n in [('请求上限 100–20000', m.max_flows), ('总容量 MiB 4–256', m.budget >> 20),
                         ('每连接消息 50–10000', m.max_messages), ('每连接 MiB 1–16', m.per_flow >> 20)]:
            ttk.Label(window, text=label).pack(anchor='w', padx=16)
            entry = ttk.Entry(window)
            entry.insert(0, str(n))
            entry.pack(padx=16, pady=4)
            fields.append(entry)

        def save():
            try:
                rows, mib, count, per_flow = [int(e.get()) for e in fields]
                if not (100 <= rows <= 20000 and 4 <= mib <= 256 and 50 <= count <= 10000 and 1 <= per_flow <= min(mib, 16)):
                    raise ValueError('请检查容量范围和单连接上限')
                self.limits_path.parent.mkdir(parents=True, exist_ok=True)
                self.limits_path.write_text(json.dumps([rows, mib, count, per_flow]), encoding='utf-8')
            except (ValueError, OSError) as error:
                messagebox.showerror('保存失败', str(error), parent=window)
                return
            window.destroy()
        ttk.Button(window, text='保存，清空全部或重启后生效', command=save).pack(padx=16, pady=10)

    def favorite(self):
        if self.active_flow in self.model.flows:
            self.model.favorites.symmetric_difference_update([self.active_flow])
            if self.collapse.get():
                self.rebuild()
            else:
                self.upsert(self.active_flow)
            self.count()

    def keep_favorites(self):
        if not self.model.favorites:
            return
        self.model.keep_favorites()
        self.traffic = {k: v for k, v in self.traffic.items() if k in self.model.flows}
        self.rebuild()
        for key in list(self.nodes):
            if key not in self.model.flows:
                self.remove(key)
        if self.active_flow not in self.model.flows:
            self.active_flow = None
            self.snapshot = None
        self.refresh()
        self.count()

    def build(self):
        bar = ttk.Frame(self.root, padding=(8, 6))
        bar.pack(fill="x")
        self.toggle = ttk.Button(bar, command=self.toggle_proxy)
        self.toggle.pack(side="left")
        ttk.Label(bar, text="端口").pack(side="left", padx=(12, 4))
        self.port_entry = ttk.Entry(bar, width=7, textvariable=self.port)
        self.port_entry.pack(side="left")
        self.lan_check = ttk.Checkbutton(bar, text="允许局域网设备连接", variable=self.lan)
        self.lan_check.pack(side="left", padx=8)
        ttk.Button(bar, text="连接与证书", command=self.connection_help).pack(side="left")
        ttk.Button(bar, text="清空请求", command=self.clear).pack(side="right")
        ttk.Checkbutton(bar, text='暂停录制', variable=self.freeze).pack(side='left')
        mqtt = ttk.Frame(self.root, padding=(8, 3))
        mqtt.pack(fill='x')
        ttk.Label(mqtt, text='原生 MQTT 上游（留空关闭）').pack(side='left')
        self.target_entry = ttk.Entry(mqtt, textvariable=self.mqtt_target, width=32)
        self.target_entry.pack(side='left')
        ttk.Label(mqtt, text='  本机端口').pack(side='left')
        self.listener_entry = ttk.Entry(mqtt, textvariable=self.mqtt_port, width=7)
        self.listener_entry.pack(side='left')
        ttk.Label(mqtt, text='  mqtt://主机:1883 或 mqtts://主机:8883').pack(side='left')
        footer = ttk.Frame(self.root, padding=(8, 4))
        footer.pack(side="bottom", fill="x")
        ttk.Label(footer, textvariable=self.indicator).pack(side="right")
        ttk.Label(footer, textvariable=self.status).pack(side="left", fill="x", expand=True)

        split = ttk.Panedwindow(self.root, orient="horizontal")
        split.pack(fill="both", expand=True)
        left = ttk.Frame(split, padding=4, width=330)
        self.tabs = ttk.Notebook(split)
        split.add(left, weight=1)
        split.add(self.tabs, weight=3)
        actions = ttk.Frame(left)
        actions.pack(fill='x')
        for title, action in [('切换收藏', self.favorite), ('清空未收藏', self.keep_favorites), ('容量', self.limits)]:
            ttk.Button(actions, text=title, command=action).pack(side='left')
        self.root.bind('<Control-d>', lambda _: self.favorite())
        ttk.Label(left, text='组合搜索  method:GET status:>=400 -is:static').pack(anchor='w')
        ttk.Entry(left, textvariable=self.search).pack(fill="x", pady=(2, 5))
        self.search.trace_add("write", self.queue_rebuild)
        self.tree = ttk.Treeview(left, show="tree", selectmode="browse")
        scroller = ttk.Scrollbar(left, command=self.tree.yview)
        self.tree.configure(yscrollcommand=scroller.set)
        scroller.pack(side="right", fill="y")
        self.tree.pack(fill="both", expand=True)
        self.tree.bind("<<TreeviewSelect>>", self.choose)
        self.texts = {}
        for name in ("概览", "请求", "响应"):
            frame, self.texts[name] = display_text(self.tabs)
            self.tabs.add(frame, text=name)
        page = ttk.Frame(self.tabs)
        self.tabs.add(page, text="消息")
        tools = ttk.Frame(page)
        tools.pack(fill='x')
        ttk.Label(tools, text='Topic').pack(side='left')
        ttk.Entry(tools, textvariable=self.topic, width=15).pack(side='left')
        ttk.Label(tools, text='字段路径').pack(side='left')
        ttk.Entry(tools, textvariable=self.field_path, width=12).pack(side='left')
        ttk.Checkbutton(tools, text='PUBLISH', variable=self.publish, command=self.refilter).pack(side='left')
        ttk.Checkbutton(tools, text='暂停显示', variable=self.paused, command=self.pause).pack(side='left')
        ttk.Button(tools, text='清空消息', command=self.clear_messages).pack(side='right')
        for variable in (self.topic, self.field_path):
            variable.trace_add('write', self.refilter)
        ttk.Label(page, textvariable=self.rate).pack(fill='x')
        panes = ttk.Panedwindow(page, orient="vertical")
        panes.pack(fill="both", expand=True)
        listing = ttk.Frame(panes)
        self.socket_list = ttk.Treeview(listing, show="headings", columns=("direction", "time", "content"), selectmode="browse")
        for key, heading, width in (("direction", "方向", 62), ("time", "时间", 95), ("content", "内容 / Topic", 320)):
            self.socket_list.heading(key, text=heading)
            self.socket_list.column(key, width=width, stretch=key == "content")
        scroll = ttk.Scrollbar(listing, command=self.socket_list.yview)
        self.socket_list.configure(yscrollcommand=scroll.set)
        scroll.pack(side="right", fill="y")
        self.socket_list.pack(fill="both", expand=True)
        self.socket_list.bind("<<TreeviewSelect>>", self.show_message)
        self.socket_list.bind("<Button-3>", self.message_menu)
        frame, self.message_text = display_text(panes)
        panes.add(listing, weight=2)
        panes.add(frame, weight=1)
        self.refresh()

    def configure_state(self, state):
        self.state = state
        busy = state in ("starting", "running", "stopping")
        for entry in (self.target_entry, self.listener_entry):
            entry.configure(state="disabled" if busy else "normal")
        self.port_entry.configure(state="disabled" if busy else "normal")
        self.lan_check.configure(state="disabled" if busy else "normal")
        self.toggle.configure(text="停止抓包" if busy else "开始抓包",
                              state="disabled" if state in ("starting", "stopping") else "normal")

    def toggle_proxy(self):
        if self.state == "running":
            self.configure_state("stopping")
            threading.Thread(target=self.runtime.stop, daemon=True).start()
            return
        try:
            extra = (self.mqtt_target.get(), int(self.mqtt_port.get())) if self.mqtt_target.get() else ()
            self.runtime.start("0.0.0.0" if self.lan.get() else "127.0.0.1", int(self.port.get()), *extra)
            self.configure_state("starting")
        except (ValueError, RuntimeError, OSError) as error:
            self.configure_state("failed")
            self.status.set(str(error))

    def poll(self):
        if self.closing:
            return
        events, lost = self.inbox.drain()
        self.lost += lost
        changed = {}
        any_evicted = False
        for event, size in events:
            evicted = []
            if event["type"] == "runtimeState":
                if event["state"] == "failed" and "exitCode" in event:
                    self.crashes.capture(None, code=event["exitCode"])
                self.configure_state(event["state"])
                if self.state in ('stopped', 'failed'):
                    finished, evicted = self.model.finish_capture(self.state)
                    changed.update(dict.fromkeys(finished, True))
                self.status.set(event.get("message") or {"running": "抓包中", "starting": "正在启动",
                                "stopped": "已停止", "failed": "启动失败"}.get(self.state, self.state))
            elif event["type"] in ("captureWarning", "debugWarning", "connectionDiagnostic"):
                self.status.set((event.get("message") or "")[:180])
            elif self.freeze.get() or event.get('paused'):
                key, evicted = self.model.apply_paused(event)
                if key:
                    changed[key] = True
            else:
                if event['type'] == 'webSocketMessage' and isinstance(event.get('socketMessage'), dict):
                    msg, fid = event['socketMessage'], event['flowID']
                    self.journal.add(fid, msg)
                    if fid in self.model.flows:
                        self.traffic.setdefault(fid, Traffic()).add(msg.get('byteCount', 0), int(time.time()))
                key, evicted = self.model.apply(event, size)
                if key:
                    changed[key] = changed.get(key, False) or event["type"] != "webSocketMessage"
            any_evicted |= bool(evicted)
            for old in evicted:
                self.traffic.pop(old, None)
                self.remove(old)
                if self.active_flow == old:
                    self.active_flow = None
                    self.snapshot = self.baseline = None
                    self.paused.set(False)
                    self.refresh()
        query = self.search.get().lower()
        needs_packets = 'topic:' in query or 'protocol:' in query
        if self.collapse.get() and changed and (needs_packets or any(changed.values()) or any_evicted):
            self.rebuild()
        for key, flow_changed in changed.items():
            if not self.collapse.get() and (flow_changed or needs_packets) and key in self.model.flows:
                self.upsert(key)
        if self.active_flow in changed:
            if changed[self.active_flow]:
                self.refresh()
            elif not self.paused.get():
                self.refresh_messages(self.active_flow)
        if changed or lost:
            self.count()
        self.root.after(40, self.poll)

    def count(self):
        m = self.model
        self.indicator.set(f"匹配 {len(self.nodes)} · 请求 {len(m.flows)}/{m.max_flows} · {m.bytes >> 20}/{m.budget >> 20} MiB · 淘汰 {m.evictions} 请求（活跃 {m.lost_connections}）/ {m.dropped} 消息" +
                           (f" · 界面过载，已略过 {self.lost} 个事件" if self.lost else ""))

    def queue_rebuild(self, *_):
        if self.rebuild_timer:
            self.root.after_cancel(self.rebuild_timer)
        self.rebuild_timer = self.root.after(150, self.rebuild)

    def rebuild(self):
        self.rebuild_timer = None
        self.groups = {}
        if self.collapse.get():
            q = self.search.get().strip()
            latest = {}
            for key, flow in self.model.flows.items():
                if flow.get('webSocket') or (flow.get('annotation') or {}).get('isPinned'):
                    continue
                if q and not matches(flow, self.model.messages.get(key, ()), key in self.model.favorites, q):
                    continue
                group = (flow.get('method'), flow.get('mappedURL') or flow.get('url'))
                old = latest.get(group)
                self.groups[key] = 1 + self.groups.get(old, 0)
                if old:
                    self.groups[old] = 0
                latest[group] = key
        for key in self.model.flows:
            self.upsert(key)
        self.count()

    def remove(self, key):
        leaf = self.nodes.pop(key, None)
        if not leaf:
            return
        self.flow_paths.pop(key, None)
        parent = self.tree.parent(leaf)
        self.tree.delete(leaf)
        while parent and not self.tree.get_children(parent):
            folder = parent
            parent = self.tree.parent(folder)
            self.folders.pop(self.reverse_folders.pop(folder), None)
            self.tree.delete(folder)

    def upsert(self, key):
        flow = self.model.flows[key]
        q = self.search.get().strip()
        if q and not matches(flow, self.model.messages.get(key, ()), key in self.model.favorites, q):
            self.remove(key)
            return
        if self.groups.get(key) == 0:
            self.remove(key)
            return
        host, dirs, label = url_parts(flow)
        mark = flow.get('annotation') or {}
        pinned = mark.get('isPinned')
        if pinned:
            host, dirs, label = '已固定', [], host + '/' + label
        if self.groups.get(key, 0) > 1:
            label = f'×{self.groups[key]}  {label}'
        color = mark.get('color')
        tags = ()
        if color in ('red', 'green', 'orange', 'purple', 'yellow', 'blue'):
            self.tree.tag_configure(color, foreground='darkgoldenrod' if color == 'yellow' else color)
            tags = (color,)
        path = (host, *dirs)
        if key in self.nodes and self.flow_paths[key] != path:
            self.remove(key)
        text = ("★ " if key in self.model.favorites else "") + ("⚠ " if flow.get("error") else "") + label[:160]
        if key in self.nodes:
            self.tree.item(self.nodes[key], text=text, tags=tags)
            if q:
                parent = self.tree.parent(self.nodes[key])
                while parent:
                    self.tree.item(parent, open=True)
                    parent = self.tree.parent(parent)
            return
        parent = ""
        for depth, part in enumerate(path, 1):
            folder = path[:depth]
            if folder not in self.folders:
                item = self.tree.insert(parent, 0 if pinned else "end", text=part[:160], open=bool(q or pinned))
                self.folders[folder] = item
                self.reverse_folders[item] = folder
            parent = self.folders[folder]
            if q:
                self.tree.item(parent, open=True)
        self.nodes[key] = self.tree.insert(parent, "end", text=text, values=(key,), tags=tags)
        self.flow_paths[key] = path

    def choose(self, *_):
        selected = self.tree.selection()
        row = self.tree.item(selected[0], "values") if selected else ()
        if self.active_flow != (row[0] if row else None):
            self.paused.set(False)
            self.snapshot = None
            self.baseline = None
        self.active_flow = row[0] if row else None
        self.refresh()

    def pause(self):
        self.snapshot = tuple(self.model.messages.get(self.active_flow, ())) if self.paused.get() else None
        self.refresh()

    def refilter(self, *_):
        for mid in self.message_items:
            self.socket_list.delete(mid)
        self.message_items = {}
        self.refresh()

    def refresh(self):
        key = self.active_flow
        flow = self.model.flows.get(key, {})
        fields = (("URL", "url"), ("转发至", "mappedURL"), ("方法", "method"), ("协议", "httpVersion"),
                  ("状态码", "statusCode"), ("状态", "reason"), ("错误", "error"))
        overview = "\n\n".join(f"{label}   {preview(str(flow[k]))}" for label, k in fields if flow.get(k))
        if flow.get("webSocket"):
            transport = flow['scheme'].upper() if native_mqtt(flow) else 'WebSocket'
            overview += "\n\n连接类型   " + transport
            overview += "\n\n连接状态   " + str(flow["webSocket"].get("state", ""))
        if flow.get("captureEndReason"):
            overview += "\n\n录制状态   " + END_LABELS[flow["captureEndReason"]]
        replace_text(self.texts["概览"], overview or "选择左侧请求查看详情")
        replace_text(self.texts["请求"], show_side(flow, "request"))
        replace_text(self.texts["响应"], show_side(flow, "response"))
        self.refresh_messages(key)

    def refresh_messages(self, key):
        messages = self.model.messages.get(key, ())
        if self.snapshot is not None and key in self.model.flows:
            messages = self.snapshot
        pattern, publish = self.topic.get(), self.publish.get()

        def keep(packet):
            return (not publish or packet.get('packetType') == 'PUBLISH') and (not pattern or packet_matches(packet, pattern))
        current = {msg['id']: msg for msg, _ in messages if not (pattern or publish) or any(keep(p) for p in msg.get('mqtt') or [])}
        for mid in self.message_items.keys() - current.keys():
            self.socket_list.delete(mid)
        for mid, msg in current.items():
            if mid in self.message_items:
                continue
            packets = msg.get("mqtt") or []
            summary = ", ".join(f"{p.get('packetType', '')} {', '.join(packet_topics(p))}".strip() for p in packets if keep(p))
            if self.field_path.get():
                summary = ', '.join((field(p.get('payloadText'), self.field_path.get()) or '—')[:160] for p in packets if keep(p))
            summary = summary or msg.get("text") or f"二进制 · {msg.get('byteCount', 0)} B"
            time = datetime.fromtimestamp(msg["timestamp"]).strftime("%H:%M:%S")
            self.socket_list.insert("", "end", iid=mid, values=("↑ 发送" if msg.get("fromClient") else "↓ 接收",
                                                                time, preview(summary[:160])))
        self.message_items = current
        self.show_message()

    def show_message(self, *_):
        selection = self.socket_list.selection()
        msg = self.message_items.get(selection[0]) if selection else None
        if self.shown_message is msg:
            return
        self.shown_message = msg
        text = ""
        if msg:
            text = (json.dumps(msg["mqtt"], ensure_ascii=False, indent=2) if msg.get("mqtt")
                    else msg.get("text") or msg.get("base64") or "")
        replace_text(self.message_text, preview(text))

    def clear_messages(self):
        self.snapshot = None
        self.paused.set(False)
        self.baseline = None
        self.inbox.clear_messages(self.active_flow)
        self.model.clear_messages(self.active_flow)
        self.rebuild()
        if self.active_flow not in self.nodes:
            self.active_flow = None
        self.refresh()

    def message_menu(self, event):
        mid = self.socket_list.identify_row(event.y)
        msg = self.message_items.get(mid) or {}
        publishes = [(i, p) for i, p in enumerate(msg.get('mqtt') or []) if p.get('packetType') == 'PUBLISH']
        if not publishes:
            return
        self.socket_list.selection_set(mid)
        snapshot = tuple(self.message_items.values())
        menu = tk.Menu(self.root, tearoff=False)
        for index, packet in publishes:
            label = '对比同 Topic 的上一条消息…'
            if len(publishes) > 1:
                label += f" · #{index + 1} {packet.get('topic', '')[:60]}"
            menu.add_command(label=label, command=lambda i=index: self.compare_publish(snapshot, mid, i))
            menu.add_command(label=f'将第 {index+1} 个报文设为基准', command=lambda i=index: self.set_baseline(msg, i))
            if self.baseline and self.baseline[0] == self.active_flow:
                menu.add_command(label=f'用第 {index+1} 个报文对比基准…',
                                 command=lambda i=index: self.compare_publish(snapshot, mid, i, self.baseline[1:]))
        # Release the snapshot when dismissed, after Tk has invoked the selected action.
        menu.bind('<Unmap>', lambda _: menu.after_idle(menu.destroy))
        try:
            menu.tk_popup(event.x_root, event.y_root)
        finally:
            menu.grab_release()

    def set_baseline(self, msg, index):
        self.baseline = (self.active_flow, msg, index)
        self.status.set('已设置基准，请右键选择另一条发布报文。')

    def compare_publish(self, messages, mid, index, baseline=None):
        panel = tk.Toplevel(self.root)
        panel.title('MQTT 消息对比')
        panel.transient(self.root)
        panel.geometry('730x460')
        panel.grab_set()
        panel.bind('<Escape>', lambda _: panel.destroy())
        msg = next(item for item in messages if item['id'] == mid)
        topic = msg['mqtt'][index].get('topic') or '（无 Topic）'
        ttk.Label(panel, text=topic, padding=(8, 4)).pack(fill='x')
        bar = ttk.Frame(panel, padding=(8, 4))
        bar.pack(fill='x')
        ttk.Label(bar, text='业务 ID 路径').pack(side='left')
        path = ttk.Entry(bar, width=16)
        path.pack(side='left', padx=4)
        if baseline:
            path.configure(state='disabled')
        ttk.Label(bar, text='忽略字段（逗号分隔）').pack(side='left')
        ignored = ttk.Entry(bar, width=20)
        ignored.pack(side='left', padx=4)
        frame, view = display_text(panel)
        frame.pack(fill='both', expand=True)

        def label(item, packet_index):
            time = datetime.fromtimestamp(item['timestamp']).strftime('%H:%M:%S.%f')[:-3]
            direction = '发送' if item.get('fromClient') else '接收'
            return f'{time} {direction} #{packet_index + 1}'

        def update(*_):
            fields = {key.strip() for key in ignored.get().replace('，', ',').split(',') if key.strip()}
            try:
                base, j, text = compare(messages, mid, index, path.get(), fields, baseline)
                text = f'基准  {label(base, j)}\n当前  {label(msg, index)}\n\n{text}'
            except ValueError as error:
                text = str(error)
            # Tcl's encoder cannot display isolated UTF-16 surrogate escapes in JSON strings.
            replace_text(view, preview(text.encode('utf-8', 'backslashreplace').decode()))

        ttk.Button(bar, text='应用', command=update).pack(side='left')
        panel.bind('<Return>', update)
        update()
        return panel

    def clear(self):
        self.protected = False
        self.baseline = None
        self.traffic.clear()
        self.groups.clear()
        self.inbox.clear()
        self.model = self.make_model()
        self.snapshot = None
        self.paused.set(False)
        for key in list(self.nodes):
            self.remove(key)
        self.active_flow = None
        self.lost = 0
        self.refresh()
        self.count()

    def connection_help(self):
        panel = tk.Toplevel(self.root)
        panel.title("连接与证书")
        f = ttk.Frame(panel, padding=16)
        f.pack(fill="both", expand=True)
        port = self.port.get()
        text = (f"本机应用：将 HTTP 和 HTTPS 代理指向 127.0.0.1:{port}。\n\n"
                f"其他设备：停止抓包，勾选「允许局域网设备连接」后重新开始。\n"
                f"在设备上把 Wi-Fi 的 HTTP 代理设为这台电脑的局域网 IP，端口 {port}。\n\n"
                "查看 HTTPS：在已设置代理的设备上打开 http://mitm.it，\n"
                "按页面说明安装并信任 CA，或导出下方的 CA 公钥证书。")
        ttk.Label(f, text=text, justify="left").pack(anchor="w")
        ttk.Button(f, text="导出 CA 证书…", command=lambda: self.export_ca(panel)).pack(anchor="w", pady=(12, 0))

    def export_ca(self, panel):
        source = self.runtime.certificate_path
        if not source.is_file():
            messagebox.showinfo("CA 证书", "请先启动一次抓包以生成证书。", parent=panel)
            return
        target = filedialog.asksaveasfilename(parent=panel, initialfile=source.name,
                                              defaultextension=source.suffix)
        if target:
            try:
                shutil.copyfile(source, target)
            except OSError as error:
                messagebox.showerror("导出失败", str(error), parent=panel)

    def close(self):
        self.closing = True
        self.telemetry.cancel.set()
        self.crashes.cancel.set()
        self.updates.cancel.set()
        self.root.withdraw()
        try:
            self.runtime.stop()
        finally:
            self.journal.stop()
            self.root.destroy()


def main():
    if sys.argv[1:] == ["--smoke-test"]:
        from portable.smoke import run
        run()
        return

    root = tk.Tk()
    if sys.argv[1:] == ["--ui-smoke-test"]:
        import tempfile
        from portable.smoke import verify_capture_ui, verify_feedback_ui, verify_privacy_ui
        sandbox = tempfile.TemporaryDirectory()
        app = Desktop(root, lambda callback: CaptureRuntime(callback, directory=Path(sandbox.name) / 'certificates'))
        try:
            root.update_idletasks()
            verify_feedback_ui(app)
            verify_privacy_ui(app)
            if session.unseal(session.seal(b'star-raft', 'smoke-test'), 'smoke-test') != b'star-raft':
                raise RuntimeError('会话加密自检失败')
            flow = {"id": "smoke", "url": "https://example.test/v1/items", "method": "GET",
                    "responseBody": {"text": "ready", "byteCount": 5}}
            app.inbox.put({"type": "request", "flow": flow})
            app.poll()
            app.tree.selection_set(app.nodes["smoke"])
            root.update()
            if "ready" not in app.texts["响应"].get("1.0", "end"):
                raise RuntimeError("响应未出现在界面中")
            for score in (0, 1):
                app.inbox.put({"type": "webSocketMessage", "flowID": "smoke", "socketMessage": {
                    "id": f"message-{score}", "timestamp": score, "mqtt": [{"packetType": "PUBLISH",
                    "topic": "sample", "payloadText": json.dumps({'score': score})}]}})
            app.poll()
            app.socket_list.selection_set("message-1")
            root.update()
            if "PUBLISH" not in app.message_text.get("1.0", "end"):
                raise RuntimeError("无法查看 MQTT 消息")
            panel = app.compare_publish(tuple(app.message_items.values()), 'message-1', 0)
            view = next(child for frame in panel.winfo_children() for child in frame.winfo_children()
                        if isinstance(child, tk.Text))
            if '变更  $.score' not in view.get('1.0', 'end'):
                raise RuntimeError('未展示 MQTT 消息之间的字段差异')
            panel.destroy()
            app.freeze.set(True)
            app.inbox.put({'type': 'request', 'flow': dict(flow, id='skipped')})
            app.poll()
            if 'skipped' in app.model.flows:
                raise RuntimeError('暂停期间仍在录制')
            app.freeze.set(False)
            app.inbox.put({'type': 'request', 'flow': dict(flow, id='latest')})
            app.poll()
            app.collapse.set(True)
            app.rebuild()
            if set(app.nodes) != {'latest'} or len(app.model.flows) != 2:
                raise RuntimeError('重复请求折叠错误')
            app.collapse.set(False)
            app.rebuild()
            app.tree.selection_set(app.nodes['smoke'])
            root.update()
            app.mark('isPinned')
            app.mark('color', 'blue')
            if not app.model.flows['smoke']['annotation'].get('isPinned'):
                raise RuntimeError('固定请求失败')
            app.workbench()
            app.detach()
            root.update()
            app.clear_messages()
            if app.socket_list.get_children() or "smoke" not in app.model.flows:
                raise RuntimeError("清空消息未保留当前请求")
            verify_capture_ui(app)
        finally:
            app.close()
            sandbox.cleanup()
        return
    app = Desktop(root)
    if app.crashes.launch():
        root.after_idle(app.ask_crash_permission)
    app.crashes.install(root)
    app.toggle_proxy()
    app.updates.schedule()
    app.telemetry.launch(app.updates.version)
    root.mainloop()


if __name__ == "__main__":
    main()
