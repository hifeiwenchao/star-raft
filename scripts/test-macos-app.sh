#!/bin/bash
# Check the final signatures and exercise the shipped executables before install.
set -euo pipefail
app=$(cd "${1:?需要指定星舟应用路径}" && pwd -P)
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"
source scripts/macos-target.sh
source scripts/macos-signing.sh
check_signing_options

js="$app/Contents/MacOS/star-raft-js"
python="$app/Contents/Helpers/ResponseDecryptPython.app/Contents/MacOS/ResponseDecryptPython"
engine="$app/Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump"
for binary in "$app/Contents/MacOS/StarRaft" "$js" "$python" "$engine"; do
  /usr/bin/lipo "$binary" -verify_arch "$STAR_RAFT_ARCH"
done
if [[ -n "${STAR_RAFT_XCODE_TEAM_ID:-}${STAR_RAFT_SIGN_IDENTITY:-}" ]]; then
  verify_release_app "$app"
else
  codesign --verify --deep --strict "$app"
fi
if [[ -n "${STAR_RAFT_XCODE_TEAM_ID:-}" ]]; then
  xcrun stapler validate "$app"
  spctl --assess --type execute --verbose=2 "$app"
fi
./scripts/test-js-decrypt.sh "$js"
./scripts/test-python-decrypt.sh "$python"
./scripts/test-bundled-engine.sh "$app"
