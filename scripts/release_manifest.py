"""Stage the four tested desktop archives and their public update metadata."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import shutil

ROOT = Path(__file__).resolve().parents[1]
PACKAGES = {
    'macos-arm64': '.dmg',
    'macos-x64': '.dmg',
    'windows-x64': '.zip',
    'linux-x64': '.tar.gz',
}


def prepare(root, tag, source, destination):
    version = (root / 'VERSION').read_text(encoding='utf-8').strip()
    if not re.fullmatch(r'(?:0|[1-9][0-9]{0,8})(?:\.(?:0|[1-9][0-9]{0,8})){2}', version) or tag != f'v{version}':
        raise ValueError('Tag must match VERSION exactly (vX.Y.Z)')
    notes = [line.strip().removeprefix('- ').strip() for line in
             (root / 'RELEASE_NOTES.md').read_text(encoding='utf-8').splitlines() if line.strip()]
    if not notes:
        raise ValueError('Missing release notes')
    assets = {}
    for key, suffix in PACKAGES.items():
        archive = source / f'StarRaft-{key}{suffix}'
        size = archive.stat().st_size
        if not 0 < size <= 1024**3:
            raise ValueError(f'Invalid size for {archive}')
        with archive.open('rb') as stream:
            digest = hashlib.file_digest(stream, 'sha256').hexdigest()
        assets[key] = {'file': f'StarRaft-{version}-{key}{suffix}', 'size': size, 'sha256': digest}
    manifest = {'version': version, 'releaseDate': datetime.now(timezone.utc).date().isoformat(),
                'releaseNotes': notes, 'platforms': assets}
    data = json.dumps(manifest, ensure_ascii=False, indent=2).encode('utf-8') + b'\n'
    if len(data) > 256 * 1024:
        raise ValueError('Release notes are too large')
    destination.mkdir()
    for key, suffix in PACKAGES.items():
        shutil.copyfile(source / f'StarRaft-{key}{suffix}', destination / assets[key]['file'])
    (destination / 'latest.json').write_bytes(data)
    (destination / 'checksums.txt').write_text(
        ''.join(f"{asset['sha256']}  {asset['file']}\n" for asset in assets.values()), encoding='utf-8')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('tag')
    parser.add_argument('source', type=Path)
    parser.add_argument('destination', type=Path)
    args = parser.parse_args()
    prepare(ROOT, args.tag, args.source, args.destination)
