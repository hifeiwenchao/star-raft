#!/bin/bash
set -euo pipefail
# AES-128 known-answer vector. The body uses the same binary protocol as the inspector.
"$1" <<'JSON' | /usr/bin/grep -q '00112233445566778899aabbccddeeff'
{"url":"https://example.test/demo","method":"GET","requestHeaders":[],"responseHeaders":[],"body":"acTg2Gp7BDDYzbeAcLTFWg==","script":"function decrypt(body,ctx){ const params=CryptoJS.lib.CipherParams.create({ciphertext:CryptoJS.lib.WordArray.create(body)}); return CryptoJS.AES.decrypt(params,CryptoJS.enc.Hex.parse('000102030405060708090a0b0c0d0e0f'),{mode:CryptoJS.mode.ECB,padding:CryptoJS.pad.NoPadding}).toString(CryptoJS.enc.Hex); }"}
JSON
