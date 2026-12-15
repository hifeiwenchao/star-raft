#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
PROJECT_ROOT="$PWD"
source scripts/macos-target.sh
./scripts/build-app.sh
dist="$mac_dist"
stage="$(mktemp -d "$dist/.star-raft-dmg.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/image"
ditto "$dist/星舟.app" "$stage/image/星舟.app"
ln -s /Applications "$stage/image/Applications"
hdiutil create -quiet -fs HFS+ -format UDZO -volname "星舟" -srcfolder "$stage/image" "$stage/星舟.dmg"
if [[ -n "${STAR_RAFT_SIGN_IDENTITY:-}" ]]; then
  codesign --timestamp --sign "$STAR_RAFT_SIGN_IDENTITY" "$stage/星舟.dmg"
fi
if [[ -n "${STAR_RAFT_NOTARY_PROFILE:-}" ]]; then
  : "${STAR_RAFT_SIGN_IDENTITY:?公证需要 Developer ID Application 签名身份}"
  args=(--keychain-profile "$STAR_RAFT_NOTARY_PROFILE")
  if [[ -n "${STAR_RAFT_NOTARY_KEYCHAIN:-}" ]]; then args+=(--keychain "$STAR_RAFT_NOTARY_KEYCHAIN"); fi
  xcrun notarytool submit "$stage/星舟.dmg" "${args[@]}" --wait
  xcrun stapler staple "$stage/星舟.dmg"
  xcrun stapler validate "$stage/星舟.dmg"
fi
hdiutil verify "$stage/星舟.dmg" >/dev/null
mv -f "$stage/星舟.dmg" "$dist/星舟.dmg"
echo "已生成 $dist/星舟.dmg"
