"""Verify the packaged proxy, addon, and certificate using only loopback and a temporary CA."""
import http.client
import http.server
import queue
import socket
import tempfile
import threading
import time
from tkinter import ttk

from portable.runtime import CaptureRuntime


def verify_privacy_ui(app):
    """The UI smoke test uses an isolated app data directory."""
    if app.crashes.enabled or app.telemetry.id_path.exists():
        raise RuntimeError('自检不应启动使用统计或自动允许崩溃报告')
    window = app.privacy_settings()
    if 'startup' in window.children:
        raise RuntimeError('隐私与诊断中不应有启动统计开关')
    labels = [child.cget('text') for child in window.winfo_children() if isinstance(child, ttk.Label)]
    forbidden = ('报告包括时间', '星舟每次启动时自动发送', '两项共用星舟')
    if any(any(text.startswith(prefix) for prefix in forbidden) for text in labels):
        raise RuntimeError('隐私与诊断不应显示详细遥测说明')
    window.nametowidget('crashes').invoke()
    if not app.crashes.authorized:
        raise RuntimeError('崩溃授权未保存')
    window.nametowidget('crashes').invoke()
    if app.crashes.state['events'] or app.crashes.enabled:
        raise RuntimeError('关闭后仍有待发报告')
    window.destroy()


def verify_feedback_ui(app):
    """Check submission eligibility and packaged Pillow codecs without sending feedback."""
    import io
    from PIL import Image
    from portable import feedback
    panel = app.feedback()
    panel.window.update_idletasks()
    empty_height = panel.window.winfo_reqheight()
    if any(isinstance(control, ttk.Radiobutton) for row in panel.editor.winfo_children()
           for control in row.winfo_children()):
        raise RuntimeError('反馈窗口不应显示类型选择')
    if panel.status.winfo_manager() or not panel.send_button.instate(['disabled']):
        raise RuntimeError('空草稿不应显示错误或允许提交')
    panel.content.insert('1.0', '问题描述')
    panel.email.set('invalid')
    if not panel.status.winfo_manager() or not panel.message.get() or not panel.send_button.instate(['disabled']):
        raise RuntimeError('邮箱格式错误时应显示提示并禁止提交')
    panel.email.set('example@example.com')
    if panel.status.winfo_manager() or panel.send_button.instate(['disabled']):
        raise RuntimeError('修正邮箱后应收起提示并允许提交纯文字')
    if panel.draft().email != 'example@example.com' or panel.draft().content != '问题描述':
        raise RuntimeError('反馈草稿应保留正文和联系邮箱')
    if set(panel.send_button.master.pack_slaves()) != {panel.close_button, panel.send_button}:
        raise RuntimeError('编辑反馈时底部只应显示关闭和提交按钮')
    for fmt in ('PNG', 'JPEG', 'WEBP'):
        buf = io.BytesIO()
        Image.new('RGB', (40, 24), 'red').save(buf, fmt)
        panel.add_images([feedback.prepare_image(buf.getvalue())])
    panel.window.update_idletasks()
    if len(panel.draft().images) != 3 or panel.send_button.instate(['disabled']):
        raise RuntimeError('应允许提交图文反馈')
    if not panel.add.instate(['disabled']) or panel.message.get():
        raise RuntimeError('添加三张图片后应禁用添加按钮且不提示错误')
    if panel.window.winfo_reqheight() > empty_height + panel.tiles.winfo_reqheight():
        raise RuntimeError('添加图片后应只增加缩略图区域')
    preview = panel.preview(0)
    preview.update_idletasks()
    if preview.photo.width() != 40 or preview.photo.height() != 24:
        raise RuntimeError('反馈图片预览异常')
    preview.nametowidget('done').invoke()
    panel.remove(1)
    if len(panel.draft().images) != 2 or panel.draft().content != '问题描述':
        raise RuntimeError('移除反馈图片失败')
    panel.content.delete('1.0', 'end')
    panel.refresh()
    if panel.send_button.instate(['disabled']):
        raise RuntimeError('应允许只提交图片')
    panel.reset()
    if (not panel.send_button.instate(['disabled']) or panel.images or panel.message.get()
            or panel.email.get() or panel.content.get('1.0', 'end-1c')):
        raise RuntimeError('新建反馈未清除旧内容')
    panel.email.set('user@example.com')
    panel.content.insert('1.0', 'temporary draft')
    panel.add_images([feedback.prepare_image(buf.getvalue())])
    panel.close()
    if panel.images or panel.operation or panel.email.get() or panel.email.trace_info() or panel.message.trace_info():
        raise RuntimeError('关闭窗口后未清除草稿或释放监听器')


def verify_capture_ui(app):
    """Exercise the packaged Tk widgets with synthetic events and no live proxy."""
    app.clear()
    flow = dict(id='socket', url='mqtt://example.test/', scheme='mqtt', method='MQTT',
                webSocket=dict(state='open', subprotocol='mqtt'))
    app.inbox.put(dict(type='request', flow=flow))
    app.inbox.put(dict(type='webSocketMessage', flowID='socket', socketMessage=dict(
        id='text', timestamp=1234, kind='text', text='a\0b')))
    app.poll()
    app.tree.selection_set(app.nodes['socket'])
    app.choose()
    app.socket_list.selection_set('text')
    app.show_message()
    if r'a\u0000b' not in app.message_text.get('1.0', 'end') or app.message_items['text']['text'] != 'a\0b':
        raise RuntimeError('消息预览未正确转义空字符')
    app.clear_messages()

    def subscription():
        app.inbox.put(dict(type='webSocketMessage', flowID='socket', socketMessage=dict(
            id='sub', timestamp=1234, mqtt=[dict(packetType='SUBSCRIBE', topics=['other', 'dev/1'])])))
        app.poll()

    app.topic.set('dev/#')
    for collapse in (False, True):
        app.collapse.set(collapse)
        app.search.set('topic:dev/#')
        subscription()
        app.tree.selection_set(app.nodes['socket'])
        app.choose()
        if 'sub' not in app.message_items:
            raise RuntimeError('消息页未匹配订阅列表中的 Topic')
        app.clear_messages()
        if app.nodes or '匹配 0' not in app.indicator.get():
            raise RuntimeError('清空消息后仍显示旧的 Topic 匹配')
        subscription()
        app.tree.selection_set(app.nodes['socket'])
        app.choose()
        # Clear between a negative query edit and its pending debounced rebuild.
        app.search.set('-topic:dev/#')
        app.clear_messages()
        if 'socket' not in app.nodes or '匹配 1' not in app.indicator.get():
            raise RuntimeError('清空消息后反向 Topic 筛选未刷新')

    app.search.set('is:error')
    app.inbox.put(dict(type='request', flow=dict(id='pending', method='GET', url='https://example.test/')))
    app.poll()
    app.freeze.set(True)
    app.inbox.put(dict(type='response', flow=dict(id='pending', endedAt=2, statusCode=503,
                                                 responseBody=dict(text='hidden'))))
    app.freeze.set(False)
    app.inbox.put(dict(type='runtimeState', state='stopped'))
    app.poll()
    if set(app.nodes) != {'pending'} or 'responseBody' in app.model.flows['pending']:
        raise RuntimeError('暂停期间结束的请求未正确保留最少状态')
    if app.model.flows['socket']['webSocket']['state'] != 'closed':
        raise RuntimeError('抓包停止后仍有活跃连接')


def run():
    payload = "星舟 capture smoke".encode()

    class Origin(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *_):
            pass

    events = queue.Queue()

    def wait_for(predicate):
        deadline = time.monotonic() + 40
        while True:
            try:
                event = events.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                raise RuntimeError("Timed out waiting for a proxy event") from None
            if event["type"] == "runtimeState" and event["state"] == "failed":
                raise RuntimeError(event["message"])
            if predicate(event):
                return event

    with tempfile.TemporaryDirectory() as directory, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Origin) as origin:
        runtime = CaptureRuntime(events.put, directory=directory)
        server_thread = threading.Thread(target=origin.serve_forever, daemon=True)
        server_thread.start()
        try:
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                port = probe.getsockname()[1]
            runtime.start("127.0.0.1", port)
            wait_for(lambda event: event["type"] == "ready")
            if not runtime.certificate_path.is_file():
                raise RuntimeError("Missing public CA certificate")
            url = f"http://127.0.0.1:{origin.server_port}/portable-smoke"
            client = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
            try:
                client.request("GET", url)
                response = client.getresponse()
                if response.status != 200 or response.read() != payload:
                    raise RuntimeError("Proxy returned an unexpected HTTP response")
            finally:
                client.close()
            response = wait_for(lambda event: event["type"] == "response" and event["flow"]["url"] == url)
            if response["flow"]["responseBody"]["text"] != payload.decode():
                raise RuntimeError("Captured body differs from the original")
            runtime.stop()
            wait_for(lambda event: event["type"] == "runtimeState" and event["state"] == "stopped")
            # Reusing both the port and CA catches orphaned native engine processes.
            certificate = runtime.certificate_path.read_bytes()
            runtime.start("127.0.0.1", port)
            wait_for(lambda event: event["type"] == "ready")
            if runtime.certificate_path.read_bytes() != certificate:
                raise RuntimeError("Restart unexpectedly replaced the CA")
        finally:
            runtime.stop()
            origin.shutdown()
            server_thread.join()


if __name__ == "__main__":
    run()
