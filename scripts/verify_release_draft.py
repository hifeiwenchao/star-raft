"""Verify prebuilt release files against an independently supplied manifest digest."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
import zipfile

from scripts.release_manifest import PACKAGES, ROOT, prepare


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify_portable(source, assets, version):
    addon = (ROOT / "engine/capture_addon.py").read_bytes()
    version_path = "StarRaft/_internal/VERSION"
    addon_path = "StarRaft/_internal/engine/capture_addon.py"
    # Check the CI archives in place. Windows checkouts can use CRLF.
    with zipfile.ZipFile(source / assets["windows-x64"]["file"]) as archive:
        require(archive.testzip() is None, "Corrupt Windows archive")
        require(archive.read(version_path).strip() == version.encode(), "Wrong Windows version")
        require(archive.read(addon_path).replace(b"\r\n", b"\n") == addon, "Wrong Windows engine")
        for name in ("StarRaft/StarRaft.exe", "StarRaft/_internal/engine/mitmdump.exe"):
            require(archive.getinfo(name).file_size > 0, f"Empty {name}")
    with tarfile.open(source / assets["linux-x64"]["file"], "r:gz") as archive:
        for name, expected in ((version_path, version.encode()), (addon_path, addon)):
            member = archive.getmember(name)
            require(member.isfile(), f"Invalid {name}")
            with archive.extractfile(member) as stream:
                data = stream.read()
            require((data.strip() if name == version_path else data) == expected, f"Wrong Linux {name}")
        for name in ("StarRaft/StarRaft", "StarRaft/_internal/engine/mitmdump"):
            member = archive.getmember(name)
            require(member.isfile() and member.size and member.mode & 0o111, f"Invalid {name}")


def verify(source, tag, digest):
    manifest = (source / "latest.json").read_bytes()
    require(re.fullmatch(r"[0-9a-f]{64}", digest) and hashlib.sha256(manifest).hexdigest() == digest,
            "Unexpected manifest digest")
    version = (ROOT / "VERSION").read_text().strip()
    require(tag == f"v{version}", "Tag does not match VERSION")
    with tempfile.TemporaryDirectory() as temp:
        stage = Path(temp)
        for platform, suffix in PACKAGES.items():
            archive = source / f"StarRaft-{version}-{platform}{suffix}"
            (stage / f"StarRaft-{platform}{suffix}").symlink_to(archive.resolve(strict=True))
        generated = stage / "expected"
        prepare(ROOT, tag, stage, generated)
        require({f.name for f in source.iterdir()} == {f.name for f in generated.iterdir()},
                "Unexpected files in draft")
        require((source / "checksums.txt").read_bytes() == (generated / "checksums.txt").read_bytes(),
                "Checksums do not match draft files")
        require((generated / "latest.json").read_bytes() == manifest,
                "Rebuild latest.json for the current release day, notes, version and downloads")
    assets = json.loads(manifest)["platforms"]
    verify_portable(source, assets, version)
    for platform, arch in (("macos-arm64", "arm64"), ("macos-x64", "x86_64")):
        asset = assets[platform]
        subprocess.run([ROOT / "scripts/verify-notarized-dmg.sh", source / asset["file"],
                        arch, asset["sha256"]], check=True)


if __name__ == "__main__":
    verify(Path(sys.argv[1]).resolve(), os.environ["RELEASE_TAG"], os.environ["MANIFEST_SHA256"])
