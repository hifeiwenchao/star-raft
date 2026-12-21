"""Read stable desktop releases and save only fully verified archives."""
from dataclasses import asdict, dataclass
from hashlib import sha256
import json
from pathlib import Path
import platform
import re
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.parse import urljoin, urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

RELEASES = 'https://github.com/hifeiwenchao/star-raft/releases'
DEFAULT_SOURCE = f'{RELEASES}/latest/download/latest.json'
DAY = 86400
MANIFEST_LIMIT = 256 * 1024


def version_number(value):
    if not isinstance(value, str) or not re.fullmatch(r'(?:0|[1-9][0-9]{0,8})(?:\.(?:0|[1-9][0-9]{0,8})){2}', value):
        raise ValueError('无效的正式版本号。')
    return tuple(map(int, value.split('.')))


def current_version():
    root = Path(sys._MEIPASS) if getattr(sys, 'frozen', False) else Path(__file__).resolve().parents[1]
    version = (root / 'VERSION').read_text(encoding='utf-8').strip()
    version_number(version)
    return version


def platform_key():
    if platform.machine().lower() in ('amd64', 'x86_64'):
        if sys.platform == 'win32':
            return 'windows-x64'
        if sys.platform == 'linux':
            return 'linux-x64'
    raise ValueError('当前平台暂无适用的安装包。')


def https_url(url):
    parts = urlsplit(url)
    if (parts.scheme != 'https' or not parts.hostname or not parts.path or parts.path.endswith("/") or parts.username is not None or parts.port == 0
            or parts.fragment or not url.isascii() or '\\' in url or any(ord(c) <= 32 for c in url)):
        raise ValueError('更新服务地址无效。')
    return url


class SecureRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return super().redirect_request(req, fp, code, msg, headers, https_url(newurl))


def fetch(url):
    # Avoid routing the updater through our own capture proxy.
    opener = build_opener(ProxyHandler({}), SecureRedirect())
    try:
        response = opener.open(Request(https_url(url), headers={"User-Agent": "StarRaft-Updater"}), timeout=20)
    except HTTPError as error:
        error.close()
        if error.code == 404:
            raise ValueError("暂时无法获取更新清单或安装包，请稍后重试。") from None
        raise ValueError(f"更新服务返回 HTTP {error.code}，请稍后重试。") from None
    if response.status != 200:
        response.close()
        raise ValueError(f"更新服务返回 HTTP {response.status}，请稍后重试。")
    return response


@dataclass
class Preferences:
    automatic: bool = True
    skipped: str = ''
    checked: int = 0

    @classmethod
    def load(cls, path):
        try:
            saved = json.loads(path.read_text(encoding='utf-8'))
            if not isinstance(saved, dict):
                return cls()
            saved.pop('source', None)  # Ignore legacy custom URLs, preserve automatic and skip settings.
            prefs = cls(**saved)
            if (type(prefs.automatic) is bool
                    and type(prefs.checked) is int and isinstance(prefs.skipped, str)):
                return prefs
        except (OSError, ValueError, TypeError, RecursionError):
            pass
        return cls()

    def save(self, path):
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
            temp = Path(out.name)
        try:
            temp.write_text(json.dumps(asdict(self)), encoding='utf-8')
            temp.replace(path)
        finally:
            temp.unlink(missing_ok=True)

    def delay(self):
        elapsed = int(time.time()) - self.checked
        return max(0, DAY - elapsed) if elapsed >= 0 else 0


@dataclass(frozen=True)
class Release:
    version: str
    date: str
    notes: list[str]
    filename: str
    size: int
    digest: str
    url: str


def check(source, installed):
    key = platform_key()
    with fetch(source) as response:
        raw = response.read(MANIFEST_LIMIT + 1)
    if len(raw) > MANIFEST_LIMIT:
        raise ValueError('更新说明过大。')
    try:
        data = json.loads(raw)
        version = data['version']
        if version_number(version) <= version_number(installed):
            return None
        asset = data['platforms'][key]
        size, digest = asset['size'], asset['sha256']
        ext = 'zip' if key == 'windows-x64' else 'tar.gz'
        filename = f'StarRaft-{version}-{key}.{ext}'
        notes, date = data['releaseNotes'], data['releaseDate']
        if (asset['file'] != filename or type(size) is not int or not 0 < size <= 1024**3
                or not re.fullmatch('[0-9a-fA-F]{64}', digest) or not isinstance(date, str)
                or not isinstance(notes, list) or not all(isinstance(note, str) for note in notes)):
            raise ValueError
        (date + ''.join(notes)).encode('utf-8')
        # The latest release may change while the offer is on screen.
        base = f'{RELEASES}/download/v{version}/' if source == DEFAULT_SOURCE else source
        return Release(version, date, notes, filename, size, digest.lower(), urljoin(base, filename))
    except (ValueError, KeyError, TypeError, RecursionError):
        raise ValueError('更新说明无效或缺少当前平台的安装包。') from None


def download(release, directory, progress, cancelled):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    target = directory / release.filename
    digest, count = sha256(), 0
    with tempfile.NamedTemporaryFile(dir=directory, suffix='.part', delete=False) as out:
        temp = Path(out.name)
    try:
        with fetch(release.url) as response, temp.open('wb') as out:
            while chunk := response.read(256 * 1024):
                if cancelled.is_set():
                    return None
                count += len(chunk)
                if count > release.size:
                    raise ValueError('安装包大于预期大小。')
                digest.update(chunk)
                out.write(chunk)
                progress(count)
        if count != release.size or digest.hexdigest() != release.digest:
            raise ValueError('安装包大小或 SHA-256 校验失败，请重新下载。')
        if cancelled.is_set():
            return None
        temp.replace(target)
        return target
    finally:
        temp.unlink(missing_ok=True)
