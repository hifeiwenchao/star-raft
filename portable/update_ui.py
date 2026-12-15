"""Tk update menu and dialogs. Worker threads never call Tk."""
from dataclasses import replace
import os
from pathlib import Path
import queue
import subprocess
import threading
import time
import tkinter as tk
from tkinter import messagebox, ttk
from tkinter.scrolledtext import ScrolledText

from portable import updates


def reveal(directory):
    if os.name == 'nt':
        os.startfile(directory)
    else:
        env = os.environ.copy()
        if 'LD_LIBRARY_PATH_ORIG' in env:
            env['LD_LIBRARY_PATH'] = env.pop('LD_LIBRARY_PATH_ORIG')
        else:
            env.pop('LD_LIBRARY_PATH', None)
        subprocess.Popen(['xdg-open', str(directory)], env=env)


class UpdateMenu:
    def __init__(self, root, directory):
        self.root = root
        self.path = directory / 'updates.json'
        self.prefs = updates.Preferences.load(self.path)
        self.version = updates.current_version()
        self.timer = None
        self.busy = False
        self.cancel = threading.Event()
        bar = tk.Menu(root)
        self.menu = tk.Menu(bar, tearoff=False)
        self.menu.add_command(label='检查更新…', command=self.check)
        self.menu.add_command(label='更新设置…', command=self.settings)
        bar.add_cascade(label='帮助', menu=self.menu)
        root.configure(menu=bar)

    def schedule(self):
        if self.timer:
            self.root.after_cancel(self.timer)
            self.timer = None
        if self.prefs.automatic:
            delay = max(5, self.prefs.delay())
            self.timer = self.root.after(delay * 1000, lambda: self.check(manual=False))

    def save(self, prefs, silent=False):
        try:
            prefs.save(self.path)
        except OSError as error:
            if not silent:
                messagebox.showerror('更新设置保存失败', str(error), parent=self.root)
                return False
        self.prefs = prefs
        return True

    def settings(self):
        window = tk.Toplevel(self.root)
        window.title('更新设置')
        window.transient(self.root)
        window.grab_set()
        content = ttk.Frame(window, padding=16)
        content.pack(fill='both', expand=True)
        auto = tk.BooleanVar(value=self.prefs.automatic)
        url = tk.StringVar(value=self.prefs.source)
        ttk.Label(content, text=f'星舟 {self.version}').pack(anchor='w')
        ttk.Checkbutton(content, text='每 24 小时自动检查更新', variable=auto).pack(anchor='w', pady=10)
        ttk.Label(content, text='更新源（HTTPS 地址，指向 latest.json）').pack(anchor='w')
        ttk.Entry(content, textvariable=url, width=64).pack(fill='x', pady=6)

        def apply():
            try:
                source = updates.https_url(url.get().strip())
            except ValueError as error:
                messagebox.showerror('更新源无效', str(error), parent=window)
                return
            prefs = self.prefs if source == self.prefs.source else updates.Preferences(source=source)
            if self.save(replace(prefs, automatic=auto.get())):
                window.destroy()
                self.schedule()

        ttk.Button(content, text='恢复默认地址', command=lambda: url.set(updates.DEFAULT_SOURCE)).pack(side='left')
        ttk.Button(content, text='保存', command=apply).pack(side='right')
        ttk.Button(content, text='取消', command=window.destroy).pack(side='right', padx=6)

    def run(self, work, finish, progress=None):
        results = queue.SimpleQueue()

        def perform():
            try:
                value = work(results.put)
            except Exception as error:
                results.put((None, error))
            else:
                results.put((value, None))

        def poll():
            while not results.empty():
                item = results.get()
                if isinstance(item, tuple):
                    finish(*item)
                    return
                progress(item)
            self.root.after(80, poll)

        threading.Thread(target=perform, daemon=True).start()
        self.root.after(80, poll)

    def check(self, manual=True):
        if self.busy or self.root.grab_current():
            if not manual:
                self.timer = self.root.after(60000, lambda: self.check(False))
            return
        self.busy = True
        self.menu.entryconfigure(0, state='disabled', label='正在检查更新…')
        self.menu.entryconfigure(1, state='disabled')
        source = self.prefs.source
        waiting = None
        if manual:
            waiting = tk.Toplevel(self.root)
            waiting.title('检查更新')
            waiting.transient(self.root)
            ttk.Label(waiting, text=f'正在检查更新…   当前版本 {self.version}', padding=20).pack()
            waiting.protocol('WM_DELETE_WINDOW', waiting.withdraw)

        def finish(release, error):
            if waiting:
                waiting.destroy()
            self.save(replace(self.prefs, checked=int(time.time())), silent=True)
            self.schedule()
            self.busy = False
            self.menu.entryconfigure(0, state='normal', label='检查更新…')
            self.menu.entryconfigure(1, state='normal')
            if error:
                if manual:
                    messagebox.showerror('检查更新失败', str(error), parent=self.root)
            elif release is None:
                if manual:
                    messagebox.showinfo('检查更新', f'星舟 {self.version} 已是最新版本。', parent=self.root)
            elif manual or release.version != self.prefs.skipped:
                self.offer(release)

        self.run(lambda _: updates.check(source, self.version), finish)

    def change_auto(self, auto):
        if self.save(replace(self.prefs, automatic=auto.get())):
            self.schedule()
        else:
            auto.set(self.prefs.automatic)

    def offer(self, release):
        window = tk.Toplevel(self.root)
        window.title('发现新版本')
        window.transient(self.root)
        window.grab_set()
        content = ttk.Frame(window, padding=16)
        content.pack(fill='both', expand=True)
        ttk.Label(content, text=f'星舟 {self.version}  →  {release.version}').pack(anchor='w')
        size = release.size / 1024**2
        ttk.Label(content, text=f'{release.date[:10]}     {size:.1f} MiB').pack(anchor='w', pady=6)
        notes = ScrolledText(content, width=58, height=10, wrap='word', padx=8, pady=8)
        notes.insert('1.0', '\n'.join('• ' + line for line in release.notes))
        notes.configure(state='disabled')
        notes.pack(fill='both', expand=True)
        auto = tk.BooleanVar(value=self.prefs.automatic)
        ttk.Checkbutton(content, text="自动检查更新", variable=auto,
                        command=lambda: self.change_auto(auto)).pack(anchor="w", pady=(8, 0))
        bar = ttk.Frame(content, padding=(0, 10, 0, 0))
        bar.pack(fill='x')

        def skip():
            if self.save(replace(self.prefs, skipped=release.version)):
                window.destroy()

        def start():
            for button in bar.winfo_children():
                button.destroy()
            self.cancel.clear()
            progress = ttk.Progressbar(bar, maximum=release.size)
            progress.pack(side='left', fill='x', expand=True)
            cancel = ttk.Button(bar, text='取消下载', command=self.cancel.set)
            cancel.pack(side='right', padx=6)
            window.protocol('WM_DELETE_WINDOW', self.cancel.set)
            directory = Path.home() / 'Downloads' / 'StarRaft'

            def done(target, error):
                window.destroy()
                if self.cancel.is_set():
                    return
                if error:
                    messagebox.showerror('下载失败', str(error), parent=self.root)
                elif target:
                    try:
                        reveal(target.parent)
                    except OSError:
                        messagebox.showinfo('已下载并校验', str(target), parent=self.root)

            self.run(lambda report: updates.download(release, directory, report, self.cancel), done,
                     lambda count: progress.configure(value=count))

        ttk.Button(bar, text='跳过此版本', command=skip).pack(side='left')
        ttk.Button(bar, text='立即下载', command=start).pack(side='right')
        ttk.Button(bar, text='稍后提醒', command=window.destroy).pack(side='right', padx=6)
