"""Build and smoke-test a standalone desktop archive on its target OS."""
import hashlib
from importlib.metadata import distribution
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import sysconfig
import tarfile
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
VERSION = "12.3.1"
# SHA-256 subjects in the upstream release's mitmproxy-12.3.1.sigstore attestation.
ARCHIVES = {
    "Windows": ("windows-x86_64.zip", "336c03e7215876af329f57c44b1b738cfb22cd29dc7cd4c0714f15c7648af829"),
    "Linux": ("linux-x86_64.tar.gz", "f7b4237f5702f6cd21357fe6e4680a7e905f8f9b816b872230d018ea696c34d5"),
}


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def bundle_engine(system, destination):
    asset, expected = ARCHIVES[system]
    filename = f"mitmproxy-{VERSION}-{asset}"
    cache = ROOT / ".build" / "engine-cache"
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / filename
    if not archive.exists() or sha256(archive) != expected:
        with tempfile.NamedTemporaryFile(dir=cache, delete=False) as tmp:
            partial = Path(tmp.name)
        try:
            with urllib.request.urlopen(f"https://downloads.mitmproxy.org/{VERSION}/{filename}", timeout=120) as src, partial.open("wb") as out:
                shutil.copyfileobj(src, out)
            if sha256(partial) != expected:
                raise ValueError(f"SHA-256 mismatch: {filename}")
            partial.replace(archive)
        finally:
            partial.unlink(missing_ok=True)
    binary = "mitmdump.exe" if system == "Windows" else "mitmdump"
    target = destination / binary
    destination.mkdir(parents=True, exist_ok=True)
    if system == "Windows":
        with zipfile.ZipFile(archive) as package, package.open(binary) as src, target.open("wb") as out:
            shutil.copyfileobj(src, out)
    else:
        with tarfile.open(archive, "r:gz") as package:
            member = package.getmember(binary)
            if not member.isfile():
                raise ValueError(f"Missing regular file: {binary}")
            with package.extractfile(member) as src, target.open("wb") as out:
                shutil.copyfileobj(src, out)
        target.chmod(0o755)


def build():
    system = platform.system()
    if system not in ARCHIVES or platform.machine().lower() not in ("amd64", "x86_64"):
        raise SystemExit("Build this archive on Windows x64 or Linux x86_64.")
    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    work = ROOT / ".build" / "portable"
    work.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=work) as temp:
        stage = Path(temp)
        subprocess.run([
            sys.executable, "-m", "PyInstaller", "--noconfirm", "--noupx", "--onedir", "--windowed",
            "--name", "StarRaft", "--paths", str(ROOT), "--specpath", str(stage),
            "--workpath", str(stage / "work"), "--distpath", str(stage / "out"),
            str(ROOT / "portable" / "app.py"),
        ], check=True, cwd=ROOT)
        folder = stage / "out" / "StarRaft"
        internal = folder / "_internal"
        shutil.copy2(ROOT / "VERSION", internal)
        engine = internal / "engine"
        bundle_engine(system, engine)
        shutil.copy2(ROOT / "engine" / "capture_addon.py", engine)
        notices = folder / "Licenses"
        notices.mkdir()
        shutil.copy2(ROOT / "packaging" / "licenses" / "mitmproxy.txt", notices)
        pillow = distribution('Pillow')
        license_path = next(item for item in pillow.files if str(item).endswith('.dist-info/licenses/LICENSE'))
        shutil.copy2(pillow.locate_file(license_path), notices / 'Pillow.txt')
        for license_file in (Path(sys.base_prefix) / "LICENSE.txt", Path(sysconfig.get_path("stdlib")) / "LICENSE.txt"):
            if license_file.is_file():
                shutil.copy2(license_file, notices / "Python.txt")
                break

        # Use the frozen executable outside the checkout. A successful smoke test
        # must use the bundled engine even if the developer also has mitmdump.
        exe = folder / ("StarRaft.exe" if system == "Windows" else "StarRaft")
        subprocess.run([str(exe), "--smoke-test"], cwd=stage, check=True, timeout=180)
        gui = [str(exe), "--ui-smoke-test"]
        if system == "Linux" and not os.environ.get("DISPLAY"):
            gui = ["xvfb-run", "-a", *gui]
        subprocess.run(gui, cwd=stage, check=True, timeout=90)
        name = f"StarRaft-{system.lower()}-x64"
        archive = Path(shutil.make_archive(str(stage / name), "zip" if system == "Windows" else "gztar",
                                           root_dir=folder.parent, base_dir=folder.name))
        target = dist / archive.name
        archive.replace(target)
        print(f"{target}  sha256={sha256(target)}", flush=True)


if __name__ == "__main__":
    build()
