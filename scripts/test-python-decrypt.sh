#!/bin/bash
set -euo pipefail
worker="$1"
# A fixed FIPS-197 vector exercises the frozen runtime and its native Crypto modules.
/usr/bin/env -i PATH=/usr/bin:/bin "$worker" <<'JSON' | /usr/bin/grep -qx '{"text": "00112233445566778899aabbccddeeff85e813540f0ab405"}'
{"body":"acTg2Gp7BDDYzbeAcLTFWg==","url":"","method":"GET","requestHeaders":[],"responseHeaders":[],"script":"from Crypto.Cipher import AES, DES\ndef decrypt(body, context):\n return AES.new(bytes(range(16)),AES.MODE_ECB).decrypt(body).hex()+DES.new(bytes.fromhex('133457799bbcdff1'),DES.MODE_ECB).encrypt(bytes.fromhex('0123456789abcdef')).hex()"}
JSON
