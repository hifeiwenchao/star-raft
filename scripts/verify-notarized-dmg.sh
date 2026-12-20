#!/bin/bash
# Validate a locally notarized Xcode export without running code from the image.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/macos-signing.sh
: "${STAR_RAFT_XCODE_TEAM_ID:?Missing Xcode signing team}"
check_signing_options
dmg=${1:?Missing disk image}
arch=${2:?Missing architecture}
expected=${3:?Missing SHA-256}
[[ "$arch" == arm64 || "$arch" == x86_64 ]] || exit 1
[[ "$expected" =~ ^[0-9a-f]{64}$ ]] || exit 1
[[ "$(shasum -a 256 < "$dmg" | cut -d' ' -f1)" == "$expected" ]] || {
  echo "Unexpected disk image digest" >&2
  exit 1
}
hdiutil verify "$dmg" >/dev/null
mount=$(mktemp -d "${TMPDIR:-/tmp}/star-raft-volume.XXXXXX")
trap 'rmdir "$mount"' EXIT
hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mount" -quiet
trap 'hdiutil detach "$mount" -quiet && rmdir "$mount"' EXIT
app="$mount/星舟.app"
[[ -d "$app" && ! -L "$app" && "$(readlink "$mount/Applications")" == /Applications ]] || exit 1
plist="$app/Contents/Info.plist"
[[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == com.feiwenchao.star-raft ]] || exit 1
for key in CFBundleVersion CFBundleShortVersionString; do
  [[ "$(plutil -extract "$key" raw "$plist")" == "$(<VERSION)" ]] || exit 1
done
verify_release_app "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=2 "$app"
for binary in "$app"/Contents/MacOS/{StarRaft,star-raft-js} \
  "$app/Contents/Helpers/ResponseDecryptPython.app/Contents/MacOS/ResponseDecryptPython" \
  "$app/Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump"; do
  lipo "$binary" -verify_arch "$arch"
done
cmp engine/capture_addon.py "$app/Contents/Resources/engine/capture_addon.py"
cmp Sources/StarRaftJS/Resources/crypto-js.js "$app/Contents/Resources/engine/crypto-js.js"
echo "Verified notarized StarRaft $(<VERSION) $arch"
