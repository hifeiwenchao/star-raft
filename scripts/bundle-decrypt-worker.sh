#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
destination="$1"
PROJECT_ROOT="$PWD"
source scripts/macos-target.sh
build="$PWD/.build/python-decrypt-$STAR_RAFT_ARCH"
env_args=(--name star-raft)
if [[ -n "${STAR_RAFT_PYTHON_PREFIX:-}" ]]; then env_args=(--prefix "$STAR_RAFT_PYTHON_PREFIX"); fi
arch_check=$(conda run "${env_args[@]}" python -c 'import platform;print(platform.machine())')
[[ "$arch_check" == "$STAR_RAFT_ARCH" ]] || { echo "解密器需要 $STAR_RAFT_ARCH Python，当前为 $arch_check" >&2; exit 1; }
mkdir -p "$build"
identity=(--hidden-import Crypto)
if [[ -n "${STAR_RAFT_SIGN_IDENTITY:-}" ]]; then
  identity=(--codesign-identity "$STAR_RAFT_SIGN_IDENTITY")
fi
conda run "${env_args[@]}" python -m PyInstaller --noconfirm --onedir --windowed \
  --target-architecture "$STAR_RAFT_ARCH" --name ResponseDecryptPython --log-level WARN \
  --exclude-module cffi --exclude-module setuptools --exclude-module readline --exclude-module curses \
  --specpath "$build" --workpath "$build/work" --distpath "$build/dist" \
  --collect-submodules Crypto.Cipher --collect-submodules Crypto.Hash \
  --hidden-import Crypto.Util.Padding --hidden-import Crypto.Protocol.KDF \
  --hidden-import urllib.parse --hidden-import hmac --hidden-import datetime \
  --hidden-import gzip --hidden-import hashlib "${identity[@]}" engine/decrypt_worker.py
mkdir -p "$(dirname "$destination")" "$2"
/usr/bin/ditto "$build/dist/ResponseDecryptPython.app" "$destination"
conda run "${env_args[@]}" python scripts/copy-python-licenses.py "$2"
