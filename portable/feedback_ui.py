"""Tk feedback editor. Network and image processing never run in the Tk event loop."""
import queue
import threading
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

from portable import feedback


class FeedbackPanel:
    def __init__(self, parent):
        self.window = window = tk.Toplevel(parent)
        window.title('意见反馈')
        window.transient(parent)
        window.grab_set()
        window.protocol('WM_DELETE_WINDOW', self.close)
        window.bind('<Escape>', lambda _: self.close())
        self.category = tk.StringVar(window, 'other')
        self.email = tk.StringVar(window)
        self.message = tk.StringVar(window)
        self.counter = tk.StringVar(window)
        self.images = []
        self.operation = None
        self.busy = False
        self.cancel = threading.Event()
        self.closed = False
        panel = ttk.Frame(window, padding=18)
        panel.pack(fill='both', expand=True)

        def note(text):
            ttk.Label(panel, text=text, justify='left', wraplength=500).pack(fill='x', pady=(4, 6))

        if not feedback.SUBMISSION_ENABLED:
            note('在线提交尚未开放。可复制正文，关闭窗口后会清除草稿，之后也不会自动发送。')
        row = ttk.Frame(panel)
        row.pack(fill='x', pady=(6, 10))
        ttk.Label(row, text='反馈类型').pack(side='left', padx=(0, 14))
        self.controls = []
        for value, name in [('bug', '问题'), ('suggestion', '建议'), ('other', '其他')]:
            radio = ttk.Radiobutton(row, text=name, value=value, variable=self.category, command=self.edited)
            radio.pack(side='left', padx=6)
            self.controls.append(radio)

        row = ttk.Frame(panel)
        row.pack(fill='x')
        ttk.Label(row, text='反馈内容（文字或截图至少一项）').pack(side='left')
        ttk.Label(row, textvariable=self.counter).pack(side='right')
        row = ttk.Frame(panel)
        row.pack(fill='both', expand=True, pady=(5, 10))
        self.content = tk.Text(row, width=54, height=7, wrap='word', padx=8, pady=6, undo=True)
        scroll = ttk.Scrollbar(row, command=self.content.yview)
        self.content.configure(yscrollcommand=scroll.set)
        scroll.pack(side='right', fill='y')
        self.content.pack(fill='both', expand=True)
        self.content.bind('<<Modified>>', self.changed)
        self.content.focus_set()

        row = ttk.Frame(panel)
        row.pack(fill='x', pady=(0, 12))
        ttk.Label(row, text='联系邮箱（选填，仅用于联系）').pack(side='left')
        entry = ttk.Entry(row, textvariable=self.email)
        entry.pack(side='left', fill='x', expand=True)
        self.controls.append(entry)
        row = ttk.Frame(panel)
        row.pack(fill='x')
        self.add = ttk.Button(row, text='添加截图…', command=self.pick)
        self.add.pack(side='right')
        ttk.Label(row, text='最多 3 张静态 PNG、JPEG 或 WebP，每张不超过 5 MiB').pack(side='left')
        self.tiles = ttk.Frame(panel)
        self.tiles.pack(fill='x')
        notice = ('提交截图后，' if feedback.SUBMISSION_ENABLED else '截图仅在本机预览。将来若提交截图，')
        notice += '拿到公开链接的人无需登录即可查看。请先打码，下架后也无法收回他人已保存的副本。'
        self.warning = ttk.Label(panel, text=notice, justify='left', wraplength=500)
        note('正式提交后，服务端会保留反馈和截图 90 天。反馈独立于使用统计和崩溃报告，不附带安装 ID、日志或抓包记录。')
        ttk.Label(panel, textvariable=self.message, wraplength=500, justify='left').pack(fill='x', pady=3)
        row = ttk.Frame(panel)
        row.pack(fill='x', pady=(6, 0))
        self.copy_button = ttk.Button(row, text='复制正文', command=self.copy)
        self.copy_button.pack(side='left')
        self.send_button = ttk.Button(row, text='提交反馈', command=self.send)
        self.send_button.pack(side='right')
        self.close_button = ttk.Button(row, text='关闭', command=self.close)
        self.close_button.pack(side='right', padx=6)
        self.new_button = ttk.Button(row, text='新建反馈', command=self.reset)
        self.email_trace = self.email.trace_add('write', lambda *_: self.edited())
        self.refresh()

    def draft(self):
        return feedback.Draft(self.content.get('1.0', 'end-1c'), self.category.get(),
                              self.email.get(), tuple(self.images))

    def changed(self, _):
        if self.content.edit_modified():
            self.content.edit_modified(False)
            self.edited()

    def edited(self):
        if not self.busy and not self.locked:
            self.message.set('')
            self.operation = None
            self.refresh()

    @property
    def locked(self):
        return bool(self.operation and (self.operation.pending or self.operation.conflict))

    def refresh(self):
        text = self.content.get('1.0', 'end-1c')
        self.counter.set(f'{len(feedback.normalized_text(text))} / 2000')
        readonly = self.busy or self.locked
        self.content.configure(state='disabled' if readonly else 'normal')
        for control in self.controls + list(self.tiles.winfo_children()):
            control.configure(state='disabled' if readonly else 'normal')
        self.add.configure(state='disabled' if readonly or len(self.images) >= 3 else 'normal')
        if self.locked and not self.busy:
            self.new_button.pack(side='right')
        else:
            self.new_button.pack_forget()
        receipt = self.operation and self.operation.receipt
        self.copy_button.configure(text='复制回执' if receipt else '复制正文',
                                   state='normal' if receipt or text.strip() else 'disabled')
        self.close_button.configure(text='停止' if self.busy else '关闭')
        can_send = feedback.SUBMISSION_ENABLED and not self.busy and not receipt
        if self.operation and self.operation.conflict:
            can_send = False
        try:
            self.draft()
        except feedback.FeedbackError as error:
            can_send = False
            if not self.message.get() and (text or self.email.get()):
                self.message.set(str(error))
        self.send_button.configure(text='已收到反馈' if receipt else '原样重试' if self.locked else '提交反馈',
                                   state='normal' if can_send else 'disabled')

    def copy(self):
        receipt = self.operation and self.operation.receipt
        self.window.clipboard_clear()
        self.window.clipboard_append(receipt or self.content.get('1.0', 'end-1c'))
        if not self.locked:
            self.message.set('正文已复制。')

    def reset(self):
        if self.busy:
            return
        self.operation = None
        self.content.configure(state='normal')
        self.content.delete('1.0', 'end')
        self.content.edit_reset()
        self.category.set('other')
        self.email.set('')
        self.images.clear()
        self.render_images()
        self.edited()

    def pick(self):
        paths = filedialog.askopenfilenames(parent=self.window, title='添加已打码的截图',
            filetypes=[('截图', '*.png *.jpg *.jpeg *.webp')])
        if not paths:
            return
        if len(paths) + len(self.images) > 3:
            self.message.set('每条反馈最多添加 3 张截图。')
            return
        self.run('正在本机处理截图…', lambda: [feedback.read_image(p) for p in paths], self.add_images)

    def add_images(self, values):
        if len(values) + len(self.images) > 3:
            self.message.set('每条反馈最多添加 3 张截图。')
            return
        self.images.extend(values)
        self.render_images()
        self.edited()

    def remove(self, index):
        del self.images[index]
        self.render_images()
        self.edited()

    def preview(self, index):
        view = tk.Toplevel(self.window)
        view.title('截图预览')
        view.transient(self.window)
        view.grab_set()
        view.photo = tk.PhotoImage(master=view, data=self.images[index].preview, format='png')
        if view.photo.width() > view.winfo_screenwidth()-60 or view.photo.height() > view.winfo_screenheight()-130:
            view.photo = view.photo.subsample(2)
        ttk.Label(view, image=view.photo).pack(padx=12, pady=12)

        def close():
            view.destroy()
            self.window.grab_set()

        view.protocol('WM_DELETE_WINDOW', close)
        view.bind('<Escape>', lambda _: close())
        ttk.Button(view, name='done', text='完成', command=close).pack(pady=(0, 10))
        return view

    def render_images(self):
        for tile in self.tiles.winfo_children():
            tile.destroy()
        if self.images:
            self.warning.pack(after=self.tiles, fill='x', pady=6)
        else:
            self.warning.pack_forget()
        for i, image in enumerate(self.images):
            photo = tk.PhotoImage(master=self.window, data=image.thumbnail, format='png')
            thumb = ttk.Button(self.tiles, image=photo, command=lambda index=i: self.preview(index))
            thumb.photo = photo
            thumb.grid(row=0, column=i, padx=4, pady=4)
            ttk.Button(self.tiles, text=f'移除截图 {i+1}', command=lambda index=i: self.remove(index)).grid(row=1, column=i)

    def send(self):
        if self.busy or not feedback.SUBMISSION_ENABLED:
            return
        try:
            draft = self.draft()
        except feedback.FeedbackError as error:
            self.message.set(str(error))
            return
        if draft.images and not messagebox.askokcancel('确认公开展示截图？', feedback.PRIVACY,
                                                       parent=self.window, default='cancel'):
            return
        if self.operation is None:
            self.operation = feedback.Submission(draft)
        operation = self.operation
        self.run('正在提交反馈…', lambda: operation.submit(confirmed=bool(draft.images), cancel=self.cancel),
                 lambda receipt: self.message.set(f'已收到反馈。回执编号  {receipt}'))

    def run(self, status, work, finish):
        self.busy = True
        self.cancel = threading.Event()
        self.message.set(status)
        self.refresh()
        result = queue.SimpleQueue()

        def worker():
            try:
                result.put((work(), None))
            except feedback.FeedbackError as error:
                result.put((None, str(error)))
            except Exception:
                result.put((None, '操作未完成，请稍后重试。'))

        def check():
            if self.closed:
                return
            if result.empty():
                self.window.after(60, check)
                return
            value, error = result.get()
            self.busy = False
            if error:
                self.message.set(error)
            elif not self.cancel.is_set() or self.locked:
                finish(value)
            else:
                self.message.set('已停止。')
            self.refresh()

        threading.Thread(target=worker, daemon=True).start()
        self.window.after(60, check)

    def close(self):
        if self.closed:
            return
        self.cancel.set()
        if self.busy:
            self.message.set('正在停止…')
            return
        self.closed = True
        self.email.trace_remove('write', self.email_trace)
        self.email.set('')
        self.images.clear()
        self.operation = None
        self.message.set('')
        self.window.destroy()
