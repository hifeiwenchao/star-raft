#!/bin/bash
# Called by build-app.sh with a fresh, unpublished app bundle.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${STAR_RAFT_XCODE_TEAM_ID:?需要指定 Xcode 开发团队}"
: "${STAR_RAFT_ARCH:?缺少构建架构}"
[[ $# == 1 && ${1##*/} == .star-raft-build.* ]] || exit 2
source scripts/macos-signing.sh
check_signing_options
app="$1/星舟.app"
codesign --verify --deep --strict "$app"

# SwiftPM builds executables, so assemble an application archive for Xcode's
# Developer ID export. Keep the archive if Apple is still processing on exit.
work=$(mktemp -d "$PWD/.build/star-raft-notary.XXXXXX")
archive="$work/StarRaft.xcarchive"
info="$archive/Info.plist"
options="$work/ExportOptions.plist"
uploaded=false
cleanup() {
  if [[ "$uploaded" == true ]]; then
    echo "已保留公证归档，可用 xcodebuild -exportNotarizedApp 继续导出 $archive" >&2
  else
    rm -rf "$work"
  fi
}
trap cleanup EXIT
mkdir -p "$archive/Products/Applications"
plutil -create xml1 "$info"
plutil -insert ArchiveVersion -integer 2 "$info"
plutil -insert CreationDate -date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$info"
plutil -insert Name -string StarRaft "$info"
plutil -insert SchemeName -string StarRaft "$info"
plutil -insert ApplicationProperties -dictionary "$info"
plutil -insert ApplicationProperties.ApplicationPath -string 'Applications/星舟.app' "$info"
plutil -insert ApplicationProperties.Architectures -array "$info"
plutil -insert ApplicationProperties.Architectures.0 -string "$STAR_RAFT_ARCH" "$info"
plutil -insert ApplicationProperties.Team -string "$STAR_RAFT_XCODE_TEAM_ID" "$info"
for key in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion; do
  value=$(plutil -extract "$key" raw "$app/Contents/Info.plist")
  plutil -insert "ApplicationProperties.$key" -string "$value" "$info"
done
mv "$app" "$archive/Products/Applications/"

plutil -create xml1 "$options"
plutil -insert method -string developer-id "$options"
plutil -insert destination -string upload "$options"
plutil -insert signingStyle -string automatic "$options"
plutil -insert teamID -string "$STAR_RAFT_XCODE_TEAM_ID" "$options"
plutil -insert stripSwiftSymbols -bool NO "$options"
echo "正在使用 Xcode 签名并提交 Apple 公证（${STAR_RAFT_ARCH}）"
xcodebuild -exportArchive -archivePath "$archive" -allowProvisioningUpdates \
  -exportOptionsPlist "$options" -exportPath "$work/upload" 2>&1 | \
  awk '!/Progress [0-9]+%: Uploading/ {print; fflush()}'
uploaded=true

# Exporting again queries the existing submission and never re-uploads it.
deadline=$((SECONDS + 3600))
until xcodebuild -exportNotarizedApp -archivePath "$archive" -exportPath "$work/export" \
    >"$work/notary.log" 2>&1; do
  if (( SECONDS >= deadline )) || ! grep -Eiq 'is processing and not ready|in progress|still processing|not yet' "$work/notary.log"; then
    cat "$work/notary.log" >&2
    exit 1
  fi
  echo "等待 Apple 公证结果…"
  sleep 30
done
# Keep the archive available until the final signed binaries actually run.
./scripts/test-macos-app.sh "$work/export/星舟.app"
mv "$work/export/星舟.app" "$app"
uploaded=false
