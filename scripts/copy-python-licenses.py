"""Install attribution for the frozen response preview runtime."""
from importlib.metadata import distribution
from pathlib import Path
import shutil
import sys
import sysconfig

destination = Path(sys.argv[1])
shutil.copyfile(Path(sysconfig.get_path("stdlib")) / "LICENSE.txt", destination / "python.txt")
for name, suffixes in {
    "pycryptodome": ["LICENSE.rst", "AUTHORS.rst"],
    "pyinstaller": ["COPYING.txt"],
}.items():
    package = distribution(name)
    for suffix in suffixes:
        path = next(p for p in package.files if ".dist-info/" in str(p) and p.name == suffix)
        shutil.copyfile(package.locate_file(path), destination / f"{name}-{suffix}")

# Read the build environment's own package metadata so versions match the shipped dylibs.
import json
for manifest in (Path(sys.prefix) / "conda-meta").glob("*.json"):
    entry = json.loads(manifest.read_text())
    name = entry["name"]
    if name in {"bzip2", "libexpat", "libffi", "libzlib", "openssl", "xz", "ncurses"}:
        notices = Path(entry["extracted_package_dir"]) / "info/licenses"
        if not notices.is_dir():
            raise RuntimeError(f"Missing license files for {name}: {notices}")
        shutil.copytree(notices, destination / name, dirs_exist_ok=True)
