#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
destination="$1"
build="$PWD/.build/python-decrypt"
mkdir -p "$build"
identity=(--hidden-import Crypto)
if [[ -n "${STAR_RAFT_SIGN_IDENTITY:-}" ]]; then
  identity=(--codesign-identity "$STAR_RAFT_SIGN_IDENTITY")
fi
conda run --name star-raft python -m PyInstaller --noconfirm --onedir --windowed \
  --target-architecture arm64 --name ResponseDecryptPython --log-level WARN \
  --exclude-module cffi --exclude-module setuptools --exclude-module readline --exclude-module curses \
  --specpath "$build" --workpath "$build/work" --distpath "$build/dist" \
  --collect-submodules Crypto.Cipher --collect-submodules Crypto.Hash \
  --hidden-import Crypto.Util.Padding --hidden-import Crypto.Protocol.KDF \
  --hidden-import urllib.parse --hidden-import hmac --hidden-import datetime \
  --hidden-import gzip --hidden-import hashlib "${identity[@]}" engine/decrypt_worker.py
mkdir -p "$(dirname "$destination")" "$2"
/usr/bin/ditto "$build/dist/ResponseDecryptPython.app" "$destination"
conda run --name star-raft python scripts/copy-python-licenses.py "$2"
worker="$destination/Contents/MacOS/ResponseDecryptPython"
# A fixed FIPS-197 vector exercises the frozen runtime and its native Crypto modules.
/usr/bin/env -i PATH=/usr/bin:/bin "$worker" <<'JSON' | /usr/bin/grep -qx '{"text": "00112233445566778899aabbccddeeff85e813540f0ab405"}'
{"body":"acTg2Gp7BDDYzbeAcLTFWg==","url":"","method":"GET","requestHeaders":[],"responseHeaders":[],"script":"from Crypto.Cipher import AES, DES\ndef decrypt(body, context):\n return AES.new(bytes(range(16)),AES.MODE_ECB).decrypt(body).hex()+DES.new(bytes.fromhex('133457799bbcdff1'),DES.MODE_ECB).encrypt(bytes.fromhex('0123456789abcdef')).hex()"}
JSON
