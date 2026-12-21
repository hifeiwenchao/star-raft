#!/bin/bash
# Run in a logged-in macOS session. Both processes use disposable apps, no proxy or network.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/star-raft-relaunch.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

cat > "$scratch/Fixture.swift" <<'SWIFT'
import AppKit

@MainActor final class Fixture: NSObject, NSApplicationDelegate {
  let installed = Bundle.main.bundleURL
  var root: URL { installed.deletingLastPathComponent() }
  var failureCase: Bool { root.lastPathComponent != "success" }
  var delayedLaunch: Bool { root.lastPathComponent == "timeout" }
  let isNew = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "2"

  func mark(_ name: String) {
    do { try Data().write(to: root.appendingPathComponent(name), options: .withoutOverwriting) }
    catch { exit(2) }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    if isNew {
      if delayedLaunch {
        Task {
          guard !(await UpdateRelaunch.waitForPreviousInstance()),
            FileManager.default.fileExists(atPath: root.appendingPathComponent("rolled-back").path) else { exit(8) }
          mark("late-launch-cancelled")
          UpdateRelaunch.requestQuit()
        }
        return
      }
      mark("launched")
      // Launch Services may already consider this process fully launched.
      if failureCase { Thread.sleep(forTimeInterval: 0.6); exit(3) }
      Task {
        guard await UpdateRelaunch.waitForPreviousInstance(),
          FileManager.default.fileExists(atPath: root.appendingPathComponent("stopped").path) else { exit(4) }
        mark("complete")
        UpdateRelaunch.requestQuit()
      }
    } else {
      // A main-queue terminate() here would deadlock the async terminateLater reply.
      Task { UpdateRelaunch.requestQuit() }
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if isNew { return .terminateNow }
    Task {
      do {
        let workspace = try UpdateWorkspace(installed: installed)
        try UpdateDiskImage.extract(root.appendingPathComponent("test.dmg"), to: workspace.staged)
        let update = try PreparedAppUpdate(workspace: workspace) { url in
          guard FileManager.default.isExecutableFile(atPath: url.appendingPathComponent("Contents/MacOS/Fixture").path)
          else { throw CocoaError(.executableNotLoadable) }
        }
        let timeout = Duration.seconds(delayedLaunch ? 3 : 30)
        try await update.install { url in try await UpdateRelaunch.open(url, timeout: timeout) }
        guard !failureCase else { exit(5) }
        try await Task.sleep(for: .milliseconds(300))
        mark("stopped")
      } catch AppUpdateError.launch where failureCase {
        mark("rolled-back")
      } catch {
        print(error)
        exit(6)
      }
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}

@main struct Main {
  @MainActor static func main() {
    DispatchQueue.global().asyncAfter(deadline: .now() + 40) { exit(7) }
    let delegate = Fixture()
    if delegate.isNew && delegate.delayedLaunch {
      delegate.mark("launched")
      // Stall before AppKit registers, so the Launch Services completion can also be late.
      Thread.sleep(forTimeInterval: 5)
    }
    NSApplication.shared.setActivationPolicy(.prohibited)
    NSApplication.shared.delegate = delegate
    withExtendedLifetime(delegate) { NSApplication.shared.run() }
  }
}
SWIFT

swiftc -parse-as-library -target "$(uname -m)-apple-macos14.0" \
  Sources/CaptureCore/{AppUpdate,ReleaseUpdate,UpdatePackage}.swift Sources/BangCapture/UpdateRelaunch.swift \
  "$scratch/Fixture.swift" -o "$scratch/Fixture"
for scenario in success failure timeout; do
  root="$scratch/$scenario"
  identifier="com.feiwenchao.star-raft.fixture.$(uuidgen)"
  for version in 1 2; do
    app="$root/星舟 Test.app"
    if [[ "$version" == 2 ]]; then app="$root/image/星舟.app"; fi
    mkdir -p "$app/Contents/MacOS"
    cp "$scratch/Fixture" "$app/Contents/MacOS/Fixture"
    plist="$app/Contents/Info.plist"
    plutil -create xml1 "$plist"
    plutil -insert CFBundleIdentifier -string "$identifier" "$plist"
    plutil -insert CFBundleExecutable -string Fixture "$plist"
    plutil -insert CFBundleName -string StarRaftUpdateTest "$plist"
    plutil -insert CFBundlePackageType -string APPL "$plist"
    plutil -insert CFBundleVersion -string "$version" "$plist"
    plutil -insert LSUIElement -bool YES "$plist"
    codesign --force --sign - --options runtime "$app"
  done
  ln -s /Applications "$root/image/Applications"
  hdiutil create -quiet -fs HFS+ -format UDZO -volname StarRaftFixture -srcfolder "$root/image" "$root/test.dmg"
  installed="$root/星舟 Test.app"
  "$installed/Contents/MacOS/Fixture"
  [[ -f "$root/launched" ]]
  actual=$(plutil -extract CFBundleVersion raw "$installed/Contents/Info.plist")
  if [[ "$scenario" == success ]]; then
    for _ in {1..50}; do [[ -f "$root/complete" ]] && break; sleep 0.1; done
    [[ "$actual" == 2 && -f "$root/complete" ]]
  else
    [[ "$actual" == 1 && -f "$root/rolled-back" ]]
    if [[ "$scenario" == timeout ]]; then
      for _ in {1..80}; do [[ -f "$root/late-launch-cancelled" ]] && break; sleep 0.1; done
      [[ -f "$root/late-launch-cancelled" ]]
    fi
  fi
  echo "PASS update relaunch $scenario"
done
