#!/bin/bash
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"
source scripts/macos-target.sh
swift build -c release --arch "$STAR_RAFT_ARCH" --product StarRaft
DIST="$mac_dist"
mkdir -p "$DIST"
STAGE="$(mktemp -d "$DIST/.star-raft-build.XXXXXX")"
APP="$DIST/星舟.app"
STAGED_APP="$STAGE/星舟.app"
PREVIOUS="$DIST/.star-raft-previous.app"
# This trap only owns the fresh staging directory, never the published app.
trap 'if [ -n "${STAGE:-}" ]; then /bin/rm -r "$STAGE"; fi' EXIT
mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources/engine"
cp "$(swift build -c release --arch "$STAR_RAFT_ARCH" --show-bin-path)/StarRaft" "$STAGED_APP/Contents/MacOS/StarRaft"
cp engine/capture_addon.py "$STAGED_APP/Contents/Resources/engine/capture_addon.py"
swift build -c release --arch "$STAR_RAFT_ARCH" --product StarRaftJS
cp "$(swift build -c release --arch "$STAR_RAFT_ARCH" --show-bin-path)/StarRaftJS" "$STAGED_APP/Contents/MacOS/star-raft-js"
cp Sources/StarRaftJS/Resources/crypto-js.js "$STAGED_APP/Contents/Resources/engine/"
if [[ -n "${STAR_RAFT_SIGN_IDENTITY:-}" ]]; then
  codesign --force --options runtime --timestamp --sign "$STAR_RAFT_SIGN_IDENTITY" "$STAGED_APP/Contents/MacOS/star-raft-js"
else
  codesign --force --sign - "$STAGED_APP/Contents/MacOS/star-raft-js"
fi
cp packaging/Info.plist "$STAGED_APP/Contents/Info.plist"
release_version=$(<VERSION)
[[ "$release_version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { echo "Invalid VERSION" >&2; exit 1; }
plutil -insert CFBundleShortVersionString -string "$release_version" "$STAGED_APP/Contents/Info.plist"
plutil -insert CFBundleVersion -string "$release_version" "$STAGED_APP/Contents/Info.plist"
if [ -f packaging/AppIcon.icns ]; then cp packaging/AppIcon.icns "$STAGED_APP/Contents/Resources/AppIcon.icns"; fi
./scripts/bundle-engine.sh "$STAGED_APP/Contents/Helpers/mitmproxy.app"
./scripts/bundle-decrypt-worker.sh "$STAGED_APP/Contents/Helpers/ResponseDecryptPython.app" "$STAGED_APP/Contents/Resources/Licenses"
mkdir -p "$STAGED_APP/Contents/Resources/Licenses"
cp packaging/licenses/crypto-js.txt packaging/licenses/mitmproxy.txt "$STAGED_APP/Contents/Resources/Licenses/"
if [[ -n "${STAR_RAFT_SIGN_IDENTITY:-}" ]]; then
  codesign --force --options runtime --timestamp --sign "$STAR_RAFT_SIGN_IDENTITY" "$STAGED_APP"
else
  codesign --force --sign - "$STAGED_APP"
fi
for binary in "$STAGED_APP/Contents/MacOS/"{StarRaft,star-raft-js} \
  "$STAGED_APP/Contents/Helpers/ResponseDecryptPython.app/Contents/MacOS/ResponseDecryptPython"; do
  /usr/bin/lipo "$binary" -verify_arch "$STAR_RAFT_ARCH"
done
codesign --verify --deep --strict "$STAGED_APP"
./scripts/test-js-decrypt.sh "$STAGED_APP/Contents/MacOS/star-raft-js"
./scripts/test-bundled-engine.sh "$STAGED_APP"
# The installer owns staging cleanup from here. Atomic directory exchange keeps
# the published path present and leaves running executables/resources intact.
INSTALL_STAGE="$STAGE"
STAGE=""
/usr/bin/swift - "$INSTALL_STAGE" "$APP" "$PREVIOUS" <<'SWIFT'
import Darwin
import Foundation

let manager = FileManager.default
let stage = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let app = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let previous = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
let fresh = stage.appendingPathComponent("星舟.app", isDirectory: true)
let marker = ".star-raft-build-backup"
var oldRemainsInStage = false
defer {
  if !oldRemainsInStage { try? manager.removeItem(at: stage) }
}
do {
  if manager.fileExists(atPath: previous.path) {
    guard manager.fileExists(atPath: previous.appendingPathComponent(marker).path) else {
      throw NSError(domain: "StarRaftBuild", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "备份位置已有非本脚本管理的文件，请先移走：\(previous.path)"])
    }
    // Keep one local rollback copy. Older build backups remain recoverable in Trash.
    try manager.trashItem(at: previous, resultingItemURL: nil)
  }
  if manager.fileExists(atPath: app.path) {
    guard renameatx_np(AT_FDCWD, fresh.path, AT_FDCWD, app.path, UInt32(RENAME_SWAP)) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    oldRemainsInStage = true
    try manager.moveItem(at: fresh, to: previous)
    oldRemainsInStage = false
    try Data().write(to: previous.appendingPathComponent(marker))
    print("上一版已保留：\(previous.path)")
  } else {
    try manager.moveItem(at: fresh, to: app)
  }
  // One-time Chinese-name migration. Keep the running old bundle recoverable,
  // but remove the second visible app with the same bundle identifier.
  let legacy = app.deletingLastPathComponent().appendingPathComponent("星筏.app", isDirectory: true)
  if manager.fileExists(atPath: legacy.path) {
    let archived = app.deletingLastPathComponent().appendingPathComponent(".star-raft-legacy-\(UUID().uuidString).app", isDirectory: true)
    try manager.moveItem(at: legacy, to: archived)
    print("旧中文名称应用已保留：\(archived.path)")
  }
  print("已生成应用：\(app.path)")
} catch {
  fputs("安装应用失败：\(error.localizedDescription)\n", stderr)
  if oldRemainsInStage { fputs("旧版已保留在：\(fresh.path)\n", stderr) }
  else { try? manager.removeItem(at: stage) }
  exit(1)
}
SWIFT
