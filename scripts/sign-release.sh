#!/bin/bash
# Called only by the tagged macOS release job on a disposable hosted runner.
set -euo pipefail
: "${RUNNER_TEMP:?Requires GitHub Actions}"
: "${MAC_CERTIFICATE_BASE64:?Missing Developer ID Application certificate}"
: "${MAC_CERTIFICATE_PASSWORD:?Missing certificate password}"
: "${APPLE_ID:?Missing Apple ID}"
: "${APPLE_TEAM_ID:?Missing team ID}"
: "${APPLE_APP_PASSWORD:?Missing app-specific password}"
umask 077
stage=$(mktemp -d "$RUNNER_TEMP/star-raft-sign.XXXXXX")
keychain="$stage/release.keychain-db"
password=$(openssl rand -hex 32)
original=$(security default-keychain -d user | tr -d '"' | sed 's/^ *//')
cleanup() {
  security default-keychain -d user -s "$original" || true
  security delete-keychain "$keychain" || true
  rm -rf "$stage"
}
trap cleanup EXIT
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security list-keychains -d user -s "$keychain" "$original"
security default-keychain -d user -s "$keychain"
printf '%s' "$MAC_CERTIFICATE_BASE64" | base64 -D > "$stage/cert.p12"
security import "$stage/cert.p12" -k "$keychain" -P "$MAC_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
identity=$(security find-identity -v -p codesigning "$keychain" | awk -v team="($APPLE_TEAM_ID)" '/Developer ID Application:/ && index($0, team) {print $2; exit}')
[[ -n "$identity" ]] || { echo 'Developer ID Application certificate does not match team' >&2; exit 1; }
rm "$stage/cert.p12"
export STAR_RAFT_SIGN_IDENTITY="$identity"
export STAR_RAFT_NOTARY_PROFILE=star-raft-release
xcrun notarytool store-credentials "$STAR_RAFT_NOTARY_PROFILE" --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" --keychain "$keychain"
export STAR_RAFT_NOTARY_KEYCHAIN="$keychain"
unset MAC_CERTIFICATE_BASE64 MAC_CERTIFICATE_PASSWORD APPLE_ID APPLE_TEAM_ID APPLE_APP_PASSWORD
./scripts/build-dmg.sh
