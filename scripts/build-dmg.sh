#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
PROJECT_ROOT="$PWD"
source scripts/macos-target.sh
source scripts/macos-signing.sh
./scripts/build-app.sh
dist="$mac_dist"
stage="$(mktemp -d "$dist/.star-raft-dmg.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/image"
ditto "$dist/星舟.app" "$stage/image/星舟.app"
if [[ -n "${STAR_RAFT_XCODE_TEAM_ID:-}${STAR_RAFT_SIGN_IDENTITY:-}" ]]; then
  verify_release_app "$stage/image/星舟.app"
fi
if [[ -n "${STAR_RAFT_XCODE_TEAM_ID:-}" ]]; then
  # The cloud identity is available to Xcode only. The app itself carries the
  # ticket and can be verified after it has been copied out of the disk image.
  xcrun stapler validate "$stage/image/星舟.app"
fi
ln -s /Applications "$stage/image/Applications"
hdiutil create -quiet -fs HFS+ -format UDZO -volname "星舟" -srcfolder "$stage/image" "$stage/星舟.dmg"
if [[ -n "${STAR_RAFT_SIGN_IDENTITY:-}" ]]; then
  codesign --timestamp --sign "$STAR_RAFT_SIGN_IDENTITY" "$stage/星舟.dmg"
  team=$(codesign -dv "$stage/image/星舟.app" 2>&1 | sed -n 's/^TeamIdentifier=//p')
  verify_developer_id "$team" "$stage/星舟.dmg"
fi
if [[ -n "${STAR_RAFT_NOTARY_PROFILE:-}" ]]; then
  args=(--keychain-profile "$STAR_RAFT_NOTARY_PROFILE")
  if [[ -n "${STAR_RAFT_NOTARY_KEYCHAIN:-}" ]]; then args+=(--keychain "$STAR_RAFT_NOTARY_KEYCHAIN"); fi
  # A completed submission may have been rejected. Only staple accepted builds.
  xcrun notarytool submit "$stage/星舟.dmg" "${args[@]}" --wait --output-format json > "$stage/notary.json"
  result=$(plutil -extract status raw "$stage/notary.json")
  submission=$(plutil -extract id raw "$stage/notary.json")
  echo "Apple 公证 $submission ($result)"
  [[ "$result" == Accepted ]] || exit 1
  xcrun stapler staple "$stage/星舟.dmg"
  xcrun stapler validate "$stage/星舟.dmg"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$stage/星舟.dmg"
fi
hdiutil verify "$stage/星舟.dmg" >/dev/null
mv -f "$stage/星舟.dmg" "$dist/星舟.dmg"
echo "已生成 $dist/星舟.dmg"
