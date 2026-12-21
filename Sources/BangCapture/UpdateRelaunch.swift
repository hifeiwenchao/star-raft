import AppKit
import notify

/// Launch the new bundle before releasing the rollback copy. Only the new
/// process waits, and only after AppKit has finished launching it.
@MainActor
enum UpdateRelaunch {
  private static let handoffKey = "STAR_RAFT_UPDATE_HANDOFF"
  static var isUpdateLaunch: Bool { ProcessInfo.processInfo.environment[handoffKey] != nil }

  // A unique macOS notification name shares one PID between the two processes.
  // No files, persistent defaults or privileged helper are needed for the handoff.
  private final class Handoff {
    private var token: Int32 = -1
    init?(_ id: UUID) {
      guard notify_register_check("com.feiwenchao.star-raft.update.\(id)", &token) == NOTIFY_STATUS_OK else {
        return nil
      }
    }
    deinit { notify_cancel(token) }
    func publish(_ pid: pid_t) -> Bool { notify_set_state(token, UInt64(pid)) == NOTIFY_STATUS_OK }
    var pid: pid_t? {
      var value: UInt64 = 0
      guard notify_get_state(token, &value) == NOTIFY_STATUS_OK else { return nil }
      return pid_t(exactly: value)
    }
  }

  static func requestQuit() {
    // terminateLater runs a nested AppKit event loop. Leave the main dispatch
    // queue first so the delegate's async save and installation can run.
    NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
  }

  static func open(_ application: URL, timeout: Duration = .seconds(30)) async throws {
    let id = UUID()
    guard let handoff = Handoff(id), handoff.publish(getpid()) else { throw CocoaError(.executableLoad) }
    var ready = false
    defer { if !ready { _ = handoff.publish(0) } }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.addsToRecentItems = false
    configuration.environment = [handoffKey: id.uuidString]
    // Launch Services itself may wait for an unresponsive app to register.
    // Apply the same deadline to that wait and to the startup acknowledgement.
    let deadline = ContinuousClock.now + timeout
    var result: Result<NSRunningApplication, Error>?
    let launch = Task { @MainActor in
      do {
        result = .success(try await NSWorkspace.shared.openApplication(at: application, configuration: configuration))
      } catch { result = .failure(error) }
    }
    defer { launch.cancel() }
    while ContinuousClock.now < deadline {
      if let instance = try result?.get() {
        guard !instance.isTerminated, instance.processIdentifier != getpid(),
          instance.bundleIdentifier == Bundle.main.bundleIdentifier else { throw CocoaError(.executableLoad) }
        // Launch Services can report success before applicationDidFinishLaunching.
        if handoff.pid == instance.processIdentifier {
          ready = true
          return
        }
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw CocoaError(.executableLoad)
  }

  static func waitForPreviousInstance() async -> Bool {
    guard let value = ProcessInfo.processInfo.environment[handoffKey] else { return true }
    guard let id = UUID(uuidString: value), let handoff = Handoff(id), let pid = handoff.pid,
      pid > 0, pid != getpid(), let previous = NSRunningApplication(processIdentifier: pid),
      previous.bundleIdentifier == Bundle.main.bundleIdentifier, handoff.publish(getpid()) else { return false }
    // Do not touch the old instance's proxy port or recovery snapshots until it exits.
    for _ in 0..<600 {
      guard !Task.isCancelled, handoff.pid == getpid() else { return false }
      if previous.isTerminated { return true }
      try? await Task.sleep(for: .milliseconds(100))
    }
    return false
  }
}
