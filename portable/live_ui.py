import csv
import json
import math
import time
import tkinter as tk
from tkinter import filedialog, messagebox, simpledialog, ttk
from portable.filters import field, packet_topics, topic_matches


def replace_text(widget, value):
    # Keep selection and scroll position on unrelated live updates.
    if getattr(widget, "_shown", None) == value:
        return
    widget._shown = value
    widget.configure(state="normal")
    widget.delete("1.0", "end")
    widget.insert("1.0", value.replace('\x00', r'\u0000'))
    widget.configure(state="disabled")


def preview(value):
    limit = 65536
    return value[:limit].replace('\x00', r'\u0000') + ("\n…（预览已截断）" if len(value) > limit else "")


def show_side(flow, side):
    if not flow:
        return ""
    headers = flow.get(side + "Headers") or []
    header_text = "\n".join(f"{h['name']}: {h['value']}" for h in headers)
    body = flow.get(side + "Body")
    if body is None:
        return preview(header_text) + "\n\n尚无正文"
    text = body.get("text")
    if text is None:
        text = "二进制 · Base64\n" + preview(body.get("base64") or "")
    notice = " · 仅保留部分内容" if body.get("truncated") else ""
    return f"{preview(header_text)}\n\n正文 · {body.get('byteCount', 0)} B{notice}\n{preview(text)}"


def text_panel(parent, title):
    panel = tk.Toplevel(parent)
    panel.title(title)
    tools = ttk.Frame(panel)
    tools.pack(fill='x')
    text = tk.Text(panel, width=100, height=30, wrap='none', state='disabled')
    for side, axis, fill in [('bottom', 'x', 'x'), ('right', 'y', 'y')]:
        bar = ttk.Scrollbar(panel, orient='horizontal' if axis == 'x' else 'vertical', command=getattr(text, axis+'view'))
        text.configure(**{axis+'scrollcommand': bar.set})
        bar.pack(side=side, fill=fill)
    text.pack(fill='both', expand=True)
    return panel, tools, text


def csv_export(parent, records):
    path = filedialog.asksaveasfilename(parent=parent, defaultextension='.csv')
    if not path:
        return
    try:
        with open(path, 'w', newline='', encoding='utf-8-sig') as handle:
            writer = csv.writer(handle)
            for row in records:
                writer.writerow(["'" + cell if cell.startswith(('=', '+', '-', '@', '\t', '\n', '\r')) else cell for cell in row])
    except OSError as exc:
        messagebox.showerror('导出失败', str(exc), parent=parent)


class LiveTools:
    def live_menu(self, bar):
        menu = tk.Menu(bar, tearoff=False)
        bar.add_cascade(label='录制与分析', menu=menu)
        menu.add_checkbutton(label='合并同方法、同 URL 请求', variable=self.collapse, command=self.rebuild)
        menu.add_command(label='固定 / 取消固定', command=lambda: self.mark('isPinned'))
        colors = tk.Menu(menu, tearoff=False)
        menu.add_cascade(label='标记颜色', menu=colors)
        for name, tag in [('无', None), ('红', 'red'), ('橙', 'orange'), ('黄', 'yellow'), ('绿', 'green'), ('蓝', 'blue'), ('紫', 'purple')]:
            colors.add_command(label=name, command=lambda c=tag: self.mark('color', c))
        menu.add_command(label='独立请求窗口', command=self.detach)
        menu.add_command(label='JSON 数组表格（请求或响应页）', command=self.grid)
        menu.add_command(label='实时 Topic 与字段追踪', command=self.workbench)
        menu.add_checkbutton(label='录制长连接到磁盘', variable=self.recording, command=self.toggle_recording)
        menu.add_command(label='浏览录制历史', command=self.history)
        self.root.after(1000, self.update_rate)

    def update_rate(self):
        if self.closing:
            return
        current = self.traffic.get(self.active_flow)
        self.rate.set(current.label(int(time.time())) if current else '')
        if self.recording.get() and self.journal.error:
            self.recording.set(False)
            self.journal.stop()
            self.status.set(self.journal.error)
        self.root.after(1000, self.update_rate)

    def mark(self, key, value=None):
        flow = self.model.flows.get(self.active_flow)
        if flow:
            mark = dict(flow.get('annotation') or {})
            mark[key] = not mark.get(key) if key == 'isPinned' else value
            flow['annotation'] = mark
            self.rebuild()

    def toggle_recording(self):
        if not self.recording.get():
            self.journal.stop()
            return
        topic = simpledialog.askstring('录制长连接', '以明文保存整帧，每小时或 100 MiB 分卷，最多 2 GiB，滚动保留 7 天。\n输入 MQTT Topic（支持 + 和 #），留空录制全部。', parent=self.root)
        if topic is None:
            self.recording.set(False)
        else:
            self.journal.start(topic)

    def history(self):
        panel, bar, text = text_panel(self.root, '长连接历史')
        files = self.journal.files()
        choose = ttk.Combobox(bar, values=[p.name for p in files], width=58, state='readonly')
        choose.pack(side='left')
        offsets = [0]
        next_offset = None

        def load(step=0):
            nonlocal next_offset
            if step == 0:
                offsets[:] = [0]
            elif step < 0 and len(offsets) > 1:
                offsets.pop()
            elif step > 0 and next_offset is not None:
                offsets.append(next_offset)
            if choose.current() < 0:
                return
            try:
                rows, next_offset = self.journal.page(files[choose.current()], offsets[-1])
                replace_text(text, json.dumps(rows, ensure_ascii=False, indent=2))
            except (OSError, RecursionError) as exc:
                replace_text(text, str(exc))
        choose.bind('<<ComboboxSelected>>', lambda _: load())
        for title, step in [('上一页', -1), ('下一页', 1)]:
            ttk.Button(bar, text=title, command=lambda s=step: load(s)).pack(side='left')
        if files:
            choose.current(0)
            load()
        else:
            replace_text(text, '暂无录制文件')

    def detach(self):
        key = self.active_flow
        if key not in self.model.flows:
            return
        panel, bar, text = text_panel(self.root, '独立请求详情')

        def update():
            flow = self.model.flows.get(key)
            if not flow:
                replace_text(text, '请求已移除')
                return
            messages = self.model.messages.get(key, ())
            latest = json.dumps(messages[-1][0], ensure_ascii=False, indent=2) if messages else ''
            replace_text(text, '\n\n'.join([flow.get('method', '') + ' ' + flow.get('url', ''), '请求', show_side(flow, 'request'),
                                           '响应 ' + str(flow.get('statusCode', '')), show_side(flow, 'response'), latest]))
            panel.after(750, update)
        update()

    def grid(self):
        flow = self.model.flows.get(self.active_flow, {})
        body = flow.get('requestBody' if self.tabs.index('current') == 1 else 'responseBody') or {}
        path = simpledialog.askstring('数组路径', '根数组留空，或输入 data.items', parent=self.root)
        if path is None:
            return
        try:
            rows = json.loads(body.get('text') or '')
            for part in path.split('.') if path else []:
                rows = rows[int(part)] if isinstance(rows, list) else rows[part]
            if not isinstance(rows, list) or not rows or len(rows) > 20000 or not all(isinstance(row, dict) for row in rows):
                raise ValueError
            keys = sorted({k for row in rows for k in row})
            if not keys or len(keys) > 128 or len(keys)*len(rows) > 500000:
                raise ValueError
        except (TypeError, ValueError, IndexError, KeyError, RecursionError):
            messagebox.showinfo('表格', '请选择对象数组，最多 2 万行、128 列、50 万个单元格。', parent=self.root)
            return
        panel = tk.Toplevel(self.root)
        panel.title('JSON 数组表格')
        panel.geometry('840x520')
        bar = ttk.Frame(panel)
        bar.pack(fill='x')
        text = tk.Text(panel, height=4, wrap='word', state='disabled')
        text.pack(side='bottom', fill='x')
        table = ttk.Treeview(panel, columns=list(range(len(keys))), show='headings', selectmode='browse')
        for i, name in enumerate(keys):
            table.heading(i, text=name)
            table.column(i, width=160, stretch=False)
        for side, axis, fill in [('bottom', 'x', 'x'), ('right', 'y', 'y')]:
            scroll = ttk.Scrollbar(panel, orient='horizontal' if axis == 'x' else 'vertical', command=getattr(table, axis+'view'))
            table.configure(**{axis+'scrollcommand': scroll.set})
            scroll.pack(side=side, fill=fill)
        table.pack(fill='both', expand=True)
        query = tk.StringVar()
        sort = ttk.Combobox(bar, values=keys, state='readonly')
        desc = tk.BooleanVar()
        ttk.Entry(bar, textvariable=query).pack(side='left')
        sort.pack(side='left')
        values = [[v if isinstance((v := row.get(k, '')), str) else json.dumps(v, ensure_ascii=False) for k in keys] for row in rows]
        shown = []

        page = 0
        count = tk.StringVar()

        def select(*_):
            selection = table.selection()
            if selection:
                row = shown[int(selection[0])]
                replace_text(text, '\n'.join(f'{key}  {val}' for key, val in zip(keys, row)))

        def render(step):
            nonlocal page
            page = max(0, min(page + step, (len(shown)-1)//200))
            table.delete(*table.get_children())
            replace_text(text, '')
            for index in range(page*200, min(len(shown), page*200+200)):
                table.insert('', 'end', iid=str(index), values=[v[:512] for v in shown[index]])
            count.set(f'{len(shown)} 行 · 第 {page+1} 页')

        def refresh(*_):
            nonlocal page
            page = 0
            term = query.get().lower()
            shown[:] = [row for row in values if any(term in cell.lower() for cell in row)]
            column = sort.current()
            if column >= 0:
                def order(row):
                    try:
                        number = float(row[column])
                        if math.isfinite(number):
                            return (0, number)
                    except ValueError:
                        pass
                    return (1, row[column])
                shown.sort(key=order, reverse=desc.get())
            render(0)
        table.bind('<<TreeviewSelect>>', select)
        ttk.Button(bar, text='上一页', command=lambda: render(-1)).pack(side='left')
        ttk.Label(bar, textvariable=count).pack(side='left')
        ttk.Button(bar, text='下一页', command=lambda: render(1)).pack(side='left')
        query.trace_add('write', refresh)
        sort.bind('<<ComboboxSelected>>', refresh)
        ttk.Checkbutton(bar, text='降序', variable=desc, command=refresh).pack(side='left')
        ttk.Button(bar, text='导出 CSV', command=lambda: csv_export(panel, [keys, *shown])).pack(side='right')
        refresh()

    def workbench(self):
        panel, bar, text = text_panel(self.root, 'MQTT 实时工作台 · 全部连接')
        topic = tk.StringVar(value=self.topic.get())
        path = tk.StringVar(value=self.field_path.get())
        group = tk.StringVar()
        threshold = tk.StringVar()
        for title, var in [('Topic', topic), ('字段', path), ('业务 ID 路径', group), ('告警 ≥', threshold)]:
            ttk.Label(bar, text=title).pack(side='left')
            ttk.Entry(bar, textvariable=var, width=13).pack(side='left')
        records = []
        ttk.Button(bar, text='导出 CSV', command=lambda: csv_export(panel, records)).pack(side='right')

        def refresh():
            groups = {}
            records[:] = [['连接', '时间', 'Topic', '类型', '业务 ID', '字段']]
            pattern, group_path, value_path = topic.get(), group.get(), path.get()
            for key, messages in self.model.messages.items():
                for msg, _ in messages:
                    packets = msg.get('mqtt') or []
                    if not packets and msg.get('text'):
                        packets = [dict(packetType='WS', topic='WebSocket', payloadText=msg['text'])]
                    for packet in packets:
                        names = [name for name in packet_topics(packet) if not pattern or topic_matches(name, pattern)]
                        if not names:
                            continue
                        payload = packet.get('payloadText') or ''
                        business = (field(payload, group_path) or '') if group_path else ''
                        value = (field(payload, value_path) or '') if value_path else payload[:256]
                        for name in names:
                            records.append([key, str(msg.get('timestamp')), name, packet['packetType'], business, value])
                            state = groups.setdefault((key, name, business, packet['packetType']), [0, 0, '', ''])
                            state[:] = [state[0]+1, state[1]+len(payload.encode()), state[3], value[:512]]
            lines = ['连接 / Topic / 业务 ID / 报文\t次数\t文本字节\t上次 → 最新']
            for key, (count, size, prev, latest) in groups.items():
                try:
                    alert = math.isfinite(float(latest)) and float(latest) >= float(threshold.get())
                except ValueError:
                    alert = False
                lines.append(('⚠ ' if alert else '') + ' / '.join(key) + f'\t{count}\t{size}\t{prev} → {latest}')
            replace_text(text, '\n'.join(lines))
            panel.after(1000, refresh)
        refresh()
