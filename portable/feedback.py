"""User-composed feedback. Drafts, upload grants and receipts stay in memory."""
from dataclasses import dataclass
from datetime import datetime
import http.client
import io
import json
from pathlib import Path
import re
import threading
import time
from urllib.parse import urlsplit
import uuid

from PIL import Image, ImageOps

from portable.telemetry import API_HOST, APP_ID, api_post, retry_seconds, send_https

BASE = 'https://' + API_HOST + '/api/telemetry/v1/'
TOKEN = BASE + 'oss_token'
SUBMIT = BASE + 'feedback/submit'
MAX_BYTES = 5 << 20
# The server may need 45 seconds for verification plus network and database time.
BINDING_MARGIN = 60


class FeedbackError(ValueError):
    """Only predefined messages may cross the UI boundary."""


@dataclass(frozen=True)
class Screenshot:
    data: bytes
    content_type: str
    preview: bytes
    thumbnail: bytes


def _screenshot(data, mime, pixels):
    # Prepare the small Tk views on the worker while the sanitized pixels are in memory.
    def view(size):
        pixels.thumbnail(size)
        buf = io.BytesIO()
        pixels.save(buf, format='PNG')
        return buf.getvalue()

    return Screenshot(data, mime, view((900, 640)), view((128, 72)))


def prepare_image(data):
    """Decode just one bounded image and send a new rendering, never the source file."""
    if not 0 < len(data) <= MAX_BYTES:
        raise FeedbackError('每张图片须在 5 MiB 以内。')
    try:
        with Image.open(io.BytesIO(data), formats=['PNG', 'JPEG', 'WEBP']) as src:
            if max(src.size) > 8192 or src.width * src.height > 20_000_000:
                raise FeedbackError('单边不能超过 8192 像素，总像素不能超过 2000 万。')
            if getattr(src, 'n_frames', 1) != 1 or getattr(src, 'is_animated', False):
                raise FeedbackError('请使用静态图片。')
            src.verify()
        with Image.open(io.BytesIO(data), formats=['PNG', 'JPEG', 'WEBP']) as src:
            oriented = ImageOps.exif_transpose(src)
            rgb = Image.new('RGB', oriented.size, 'white')
            if 'A' in oriented.getbands() or 'transparency' in oriented.info:
                rgba = oriented.convert('RGBA')
                rgb.paste(rgba, mask=rgba.getchannel('A'))
            else:
                rgb.paste(oriented.convert('RGB'))
            if src.format != 'JPEG':
                buf = io.BytesIO()
                rgb.save(buf, format='PNG')
                if buf.tell() <= MAX_BYTES:
                    return _screenshot(buf.getvalue(), 'image/png', rgb)
            buf = io.BytesIO()
            rgb.save(buf, format='JPEG', quality=90)
            if buf.tell() > MAX_BYTES:
                raise FeedbackError('处理后的图片超过 5 MiB，请压缩后再添加。')
            return _screenshot(buf.getvalue(), 'image/jpeg', rgb)
    except FeedbackError:
        raise
    except (Image.DecompressionBombError, OSError, ValueError, SyntaxError, OverflowError, EOFError, MemoryError):
        raise FeedbackError('请使用完整的静态 PNG、JPEG 或 WebP 图片。') from None


def read_image(path):
    try:
        if not Path(path).is_file():
            raise FeedbackError('请选择本机图片文件。')
        with open(path, 'rb') as file:
            return prepare_image(file.read(MAX_BYTES + 1))
    except OSError:
        raise FeedbackError('无法读取所选图片。') from None


def _valid_email(value):
    local, _, domain = value.partition('@')
    if (len(value) > 254
            or not re.fullmatch(r"[\w!#$%&'*+/=?^_~{|}.-]+", local)
            or '..' in local or local.startswith('.') or local.endswith('.')
            or not re.fullmatch(r'[\w.-]+', domain)):
        return False
    try:
        hostname = domain.lower().encode('idna').decode()
        return (len(value.encode('utf-8')) <= 254 and _valid_domain(hostname)
                and hostname.rsplit('.', 1)[-1] not in ('test', 'local', 'localhost', 'invalid', 'onion'))
    except UnicodeError:
        return False


def _valid_domain(hostname):
    labels = hostname.split('.')
    return (len(hostname) <= 253 and len(labels) > 1 and labels[-1][-1:].isalpha()
            and all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', label) for label in labels))


def normalized_text(value):
    return value.replace('\r\n', '\n').replace('\r', '\n')


@dataclass(frozen=True)
class Draft:
    content: str = ''
    category: str = 'other'
    email: str = ''
    images: tuple[Screenshot, ...] = ()

    def __post_init__(self):
        content = normalized_text(self.content)
        email = self.email.strip()
        if self.category not in ('bug', 'suggestion', 'other'):
            raise FeedbackError('请选择反馈类型。')
        if len(content) > 2000 or re.search(r'[\x00-\x08\x0b-\x1f\x7f\ud800-\udfff]', content):
            raise FeedbackError('正文限 2000 个字符，请移除特殊控制字符。')
        if not content.strip() and not self.images:
            raise FeedbackError('请填写反馈内容或添加图片。')
        if email and not _valid_email(email):
            raise FeedbackError('请填写一个有效邮箱，或留空。')
        if len(self.images) > 3:
            raise FeedbackError('每条反馈最多添加 3 张图片。')
        object.__setattr__(self, 'content', content if content.strip() else '')
        object.__setattr__(self, 'email', email)
        object.__setattr__(self, 'images', tuple(self.images))


def _encode(value):
    body = json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode()
    if len(body) > 32768:
        raise FeedbackError('反馈内容过长，请精简后再试。')
    return body


def _id(value):
    if not isinstance(value, str) or str(uuid.UUID(value, version=4)) != value:
        raise ValueError
    return value


def _url(value):
    if not isinstance(value, str) or not re.fullmatch(r'https://[A-Za-z0-9.-]+(?::443)?/?', value):
        raise ValueError
    parsed = urlsplit(value)
    if (not parsed.hostname or not _valid_domain(parsed.hostname)
            or not re.fullmatch(re.escape(APP_ID) + r'\.oss-[a-z][a-z0-9]*(?:-[a-z0-9]+)+\.aliyuncs\.com',
                                parsed.hostname)):
        raise ValueError
    return parsed.hostname


def _send(url, body, content_type):
    if url in (TOKEN, SUBMIT):
        return api_post(url[len(BASE):], body)
    return send_https(_url(url), '/', body, content_type, 30)


def _multipart(fields, image):
    boundary = 'StarRaft' + uuid.uuid4().hex
    chunks = []
    for key, value in fields.items():
        chunks.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{key}"\r\n\r\n{value}\r\n'.encode())
    chunks.append((f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="screenshot"\r\n'
                   f'Content-Type: {image.content_type}\r\n\r\n').encode())
    chunks.extend((image.data, f'\r\n--{boundary}--\r\n'.encode()))
    return b''.join(chunks), 'multipart/form-data; boundary=' + boundary


def _form(item, image):
    fields = item['fields']
    _url(item['upload_url'])
    upload_id = _id(item['upload_id'])
    if not all(item[key].endswith('Z') for key in ('expires_at', 'bind_expires_at')):
        raise ValueError
    expiry = datetime.fromisoformat(item['expires_at'])
    binding = datetime.fromisoformat(item['bind_expires_at'])
    if (not expiry.tzinfo or not binding.tzinfo or expiry >= binding or expiry.timestamp() <= time.time()
            or not isinstance(fields, dict)
            or not all(isinstance(v, str) and not re.search(r'[\ud800-\udfff]', v)
                       and k.lower() != 'file' and re.fullmatch(r'[a-zA-Z0-9_.-]+', k)
                       for k, v in fields.items())
            or fields.get('Content-Type') != image.content_type or fields.get('success_action_status') != '201'
            or fields.get('Cache-Control') != 'no-store' or fields.get('x-oss-forbid-overwrite') != 'true'
            or fields.get('x-oss-signature-version') != 'OSS4-HMAC-SHA256'
            or not all(fields.get(key) for key in ('key', 'policy', 'x-oss-signature', 'x-oss-credential', 'x-oss-date'))):
        raise ValueError
    return upload_id, expiry.timestamp(), binding.timestamp()


def _response(raw):
    try:
        value = json.loads(raw)
        if type(value['code']) is int and value['code'] == 0 and isinstance(value['data'], dict):
            return value['data']
    except (ValueError, KeyError, TypeError, RecursionError):
        pass
    raise FeedbackError('暂未确认提交结果，请原样重试。')


class Submission:
    """Keep one request ID across corrections. Freeze the bytes once delivery is uncertain."""
    def __init__(self, draft, *, send=None):
        self.draft = draft
        self.send = send or _send
        self.request_id = str(uuid.uuid4())
        self.uploaded = {}
        self.pending = None
        self.receipt = None
        self.conflict = False
        self.retry_at = 0
        self.retry_deadline = time.monotonic() + 86400
        self.lock = threading.Lock()

    def _request(self, url, body, cancel, mime='application/json', *, retrying=False):
        for delay in (5, 30, None):
            if cancel.is_set():
                raise FeedbackError('已停止发送。')
            try:
                status, retry, raw = self.send(url, body, mime)
            except (OSError, http.client.HTTPException):
                status, retry, raw = 503, None, b''
            if url not in (TOKEN, SUBMIT):
                if status != 201:
                    raise FeedbackError('图片上传失败，尚未提交。请重试未完成的图片。')
                return
            if status == 200:
                return _response(raw)
            if status == 409:
                self.conflict = True
                raise FeedbackError('提交请求冲突，请勿重复提交。')
            if status == 429 or 500 <= status <= 599:
                seconds = retry_seconds(retry, 60 if status == 429 else 0)
                self.retry_at = time.time() + seconds
                if url == SUBMIT and delay and max(delay, seconds) < self.retry_deadline - time.monotonic():
                    if cancel.wait(max(delay, seconds)):
                        raise FeedbackError('已停止发送，提交结果尚未确认。')
                    if time.monotonic() >= self.retry_deadline:
                        raise FeedbackError('请稍后原样重试。')
                    retrying = True
                    continue
                raise FeedbackError('服务暂不可用或请求频繁，请稍后原样重试。')
            if status in (400, 403, 404, 413, 415, 422):
                if retrying:
                    raise FeedbackError('暂未确认提交结果，请原样重试。')
                self.pending = None
                if status == 422 and url == SUBMIT:
                    raise FeedbackError('请检查内容、邮箱或图片，修改后重试。')
                if url == TOKEN or self.draft.images:
                    raise FeedbackError('图片服务不可用。可以稍后重试，或自行移除图片后提交文字。')
                raise FeedbackError('反馈服务暂不可用，请稍后再试。')
            raise FeedbackError('暂未确认提交结果，请原样重试。')

    def _revise(self, draft):
        # A removed and re-added image needs a new grant even if the pixels are identical.
        remaining = self.uploaded.copy()
        self.uploaded = {}
        for index, image in enumerate(draft.images):
            prior = next((i for i in remaining if self.draft.images[i] is image), None)
            if prior is not None:
                self.uploaded[index] = remaining.pop(prior)
        self.draft = draft

    def _upload(self, cancel):
        missing = [i for i in range(len(self.draft.images))
                   if i not in self.uploaded or self.uploaded[i][1] <= time.time() + BINDING_MARGIN]
        if not missing:
            return
        images = self.draft.images
        files = [dict(content_type=images[i].content_type, size=len(images[i].data)) for i in missing]
        body = _encode(dict(app_id=APP_ID, scene='feedback_screenshot', request_id=self.request_id, files=files))
        data = self._request(TOKEN, body, cancel)
        try:
            forms = data['uploads']
            if not isinstance(forms, list) or len(forms) != len(missing):
                raise ValueError
            parsed = [_form(item, images[i]) for item, i in zip(forms, missing)]
            ids = [v[0] for v in parsed] + [v[0] for i, v in self.uploaded.items() if i not in missing]
            if len(ids) != len(set(ids)):
                raise ValueError
        except (KeyError, TypeError, ValueError, AttributeError, OverflowError, OSError):
            raise FeedbackError('图片上传凭证无效，请重试。') from None
        for item, i, (upload_id, expiry, binding) in zip(forms, missing, parsed):
            if time.time() >= expiry:
                raise FeedbackError('图片上传凭证已过期，请重试。')
            payload, mime = _multipart(item['fields'], images[i])
            self._request(item['upload_url'], payload, cancel, mime)
            self.uploaded[i] = upload_id, binding

    def submit(self, *, cancel=None, draft=None):
        if not self.lock.acquire(blocking=False):
            raise FeedbackError('正在提交，请稍候。')
        try:
            if self.receipt:
                return self.receipt
            if self.conflict:
                raise FeedbackError('提交请求冲突，请勿重复提交。')
            if time.time() < self.retry_at:
                raise FeedbackError('请求频繁，请稍后重试。')
            cancel = cancel or threading.Event()
            retrying = self.pending is not None
            if not retrying:
                if draft is not None:
                    self._revise(draft)
                self._upload(cancel)
                fields = dict(app_id=APP_ID, request_id=self.request_id)
                if self.draft.content:
                    fields['content'] = self.draft.content
                if self.draft.email:
                    fields['email'] = self.draft.email
                if self.draft.category != 'other':
                    fields['category'] = self.draft.category
                if self.draft.images:
                    if any(until <= time.time() + BINDING_MARGIN for _, until in self.uploaded.values()):
                        raise FeedbackError('图片已过期，请重试。')
                    fields['upload_ids'] = [self.uploaded[i][0] for i in range(len(self.draft.images))]
                self.pending = _encode(fields)
            data = self._request(SUBMIT, self.pending, cancel, retrying=retrying)
            try:
                self.receipt = _id(data['feedback_id'])
            except (KeyError, TypeError, ValueError):
                raise FeedbackError('暂未确认提交结果，请原样重试。') from None
            return self.receipt
        finally:
            self.lock.release()
