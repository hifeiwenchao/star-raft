#!/bin/bash
# Local tests only. No Apple account, signing key, or network is required.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/macos-signing.sh
unset STAR_RAFT_XCODE_TEAM_ID STAR_RAFT_SIGN_IDENTITY STAR_RAFT_NOTARY_PROFILE STAR_RAFT_NOTARY_KEYCHAIN

must_fail() {
  if "$@" >/dev/null 2>&1; then
    echo "Unexpected success: $*" >&2
    exit 1
  fi
}

check_signing_options
STAR_RAFT_XCODE_TEAM_ID=AB12CD34EF check_signing_options
STAR_RAFT_SIGN_IDENTITY=fixture check_signing_options
STAR_RAFT_SIGN_IDENTITY=fixture STAR_RAFT_NOTARY_PROFILE=release check_signing_options
STAR_RAFT_SIGN_IDENTITY=fixture STAR_RAFT_NOTARY_PROFILE=release STAR_RAFT_NOTARY_KEYCHAIN=fixture check_signing_options
STAR_RAFT_XCODE_TEAM_ID='' must_fail check_signing_options
STAR_RAFT_XCODE_TEAM_ID='bad team' must_fail check_signing_options
STAR_RAFT_XCODE_TEAM_ID=AB12CD34EF STAR_RAFT_SIGN_IDENTITY=fixture must_fail check_signing_options
STAR_RAFT_XCODE_TEAM_ID=AB12CD34EF STAR_RAFT_NOTARY_PROFILE=release must_fail check_signing_options
STAR_RAFT_NOTARY_KEYCHAIN=fixture must_fail check_signing_options
STAR_RAFT_NOTARY_PROFILE=release must_fail check_signing_options
STAR_RAFT_SIGN_IDENTITY=fixture STAR_RAFT_NOTARY_PROFILE='' must_fail check_signing_options
STAR_RAFT_SIGN_IDENTITY=fixture STAR_RAFT_NOTARY_PROFILE=release STAR_RAFT_NOTARY_KEYCHAIN='' must_fail check_signing_options
STAR_RAFT_SIGN_IDENTITY='' must_fail check_signing_options
STAR_RAFT_SIGN_IDENTITY=- must_fail check_signing_options

scratch=$(mktemp -d "${TMPDIR:-/tmp}/star-raft-signing.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
# GitHub substitutes an empty string for an unavailable secret. An empty PATH
# keeps this test from touching a real keychain even if preflight regresses.
secrets=(MAC_CERTIFICATE_BASE64 MAC_CERTIFICATE_PASSWORD APPLE_ID APPLE_TEAM_ID APPLE_APP_PASSWORD)
for missing in "${secrets[@]}"; do
  if (
    for key in "${secrets[@]}"; do export "$key=fixture"; done
    export "$missing="
    PATH="$scratch" RUNNER_TEMP="$scratch" /bin/bash scripts/sign-release.sh
  ) >"$scratch/preflight.log" 2>&1 || ! grep -q "$missing:" "$scratch/preflight.log"; then
    echo "Release preflight did not reject missing $missing" >&2
    exit 1
  fi
done

binary="$scratch/test helper"
echo 'int main(void) { return 0; }' | xcrun clang -x c - -o "$binary"
sign_macos_code "$binary"
codesign --verify --strict "$binary"
must_fail verify_developer_id "" "$binary"
STAR_RAFT_XCODE_TEAM_ID=AB12CD34EF sign_macos_code "$binary"
codesign --verify --strict "$binary"
details=$(codesign -dvv "$binary" 2>&1)
[[ "$details" == *"Runtime Version="* ]]
must_fail verify_developer_id AB12CD34EF "$binary"
must_fail verify_developer_id "" /usr/bin/true
echo 'PASS macOS signing configuration, Hardened Runtime and Developer ID checks'
