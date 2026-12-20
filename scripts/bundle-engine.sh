#!/bin/bash
set -euo pipefail

[[ $# -eq 1 && ${1##*/} == mitmproxy.app ]] || {
  echo "Usage: $0 <staging directory>/Contents/Helpers/mitmproxy.app" >&2
  exit 2
}
destination=$1
if [[ -e "$destination" || -L "$destination" ]]; then
  echo "引擎暂存目标已存在：$destination" >&2
  exit 1
fi

project_root="$(cd "$(dirname "$0")/.." && pwd)"
version=12.3.1
PROJECT_ROOT="$project_root"
source "$project_root/scripts/macos-target.sh"
archive="mitmproxy-$version-macos-$STAR_RAFT_ARCH.tar.gz"
# Verified against Homebrew/homebrew-cask at 00a6bd78687c941fa426e329224d802fd35f805e,
# Casks/m/mitmproxy.rb. Pin the exact official distribution used by the release.
digest=9b7f7a8e3fd1b1544089c937c579ef1f0f503f0ea598c25bda9eab077c735b93
if [[ "$STAR_RAFT_ARCH" == x86_64 ]]; then
  digest=f4cf5e563e7068af297a27be97686f58917760d3c0dcc6a997ca83f6f5ffb3db
fi
cache="$project_root/.build/engine-cache"
mkdir -p "$cache" "$(dirname "$destination")"
scratch="$(mktemp -d "$(dirname "$destination")/.engine.XXXXXX")"
download=''
cleanup() {
  /bin/rm -r "$scratch"
  if [[ -n "$download" && -f "$download" ]]; then /bin/rm "$download"; fi
}
trap cleanup EXIT

verified() {
  [[ -f "$1" ]] && [[ "$(/usr/bin/shasum -a 256 < "$1" | /usr/bin/cut -d" " -f1)" == "$digest" ]]
}

if ! verified "$cache/$archive"; then
  download="$(mktemp "$cache/.download.XXXXXX")"
  /usr/bin/curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --retry 2 --connect-timeout 20 --max-time 600 \
    --output "$download" "https://downloads.mitmproxy.org/$version/$archive"
  verified "$download" || { echo "mitmproxy 压缩包 SHA-256 不匹配" >&2; exit 1; }
  mv "$download" "$cache/$archive"
  download=''
fi

/usr/bin/tar -xzf "$cache/$archive" -C "$scratch" mitmproxy.app
engine="$scratch/mitmproxy.app/Contents/MacOS/mitmdump"
[[ -x "$engine" ]] || { echo "引擎归档缺少 mitmdump" >&2; exit 1; }
/usr/bin/lipo "$engine" -verify_arch "$STAR_RAFT_ARCH"
/usr/bin/codesign --verify --deep --strict "$scratch/mitmproxy.app"
if [[ -n "${STAR_RAFT_XCODE_TEAM_ID:-}" ]]; then
  # Xcode re-signs Mach-O files but skips the upstream shell launcher, which
  # would invalidate the enclosing bundle. Use the native entry point we run.
  contents="$scratch/mitmproxy.app/Contents"
  /usr/bin/codesign --remove-signature "$scratch/mitmproxy.app"
  /usr/bin/plutil -replace CFBundleExecutable -string mitmdump "$contents/Info.plist"
  /usr/bin/plutil -replace CFBundleIdentifier -string com.feiwenchao.star-raft.mitmdump "$contents/Info.plist"
  /bin/rm "$contents/MacOS/"{.mitmproxy-wrapper,mitmproxy,mitmweb}
  # The Intel Python runtime uses libffi executable closures when importing
  # ctypes. Keep this upstream exception on mitmdump alone, not the host app.
  args=(--force --sign - --options runtime)
  if [[ "$STAR_RAFT_ARCH" == x86_64 ]]; then
    args+=(--entitlements "$project_root/packaging/mitmdump-x86_64.entitlements")
  fi
  /usr/bin/codesign "${args[@]}" "$scratch/mitmproxy.app"
fi
mv "$scratch/mitmproxy.app" "$destination"
