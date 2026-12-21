import AppKit
import CaptureCore
import SwiftUI

@MainActor
final class UpdateController: NSObject, ObservableObject, NSWindowDelegate {
  static let shared = UpdateController()
  static let installedVersion: String = {
    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String { return version }
    // SwiftPM development builds have no application Info.plist.
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8))?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? "未知"
  }()

  enum State {
    case checking, current, available(ReleaseUpdate), downloading(ReleaseUpdate, Double)
    case installing(ReleaseUpdate, PreparedAppUpdate), failed(String)
  }
  typealias Prepare = (ReleaseUpdate, @escaping @Sendable (Double) -> Void) async throws -> PreparedAppUpdate
  @Published private(set) var state = State.checking
  @Published var automatic: Bool {
    didSet {
      defaults.set(automatic, forKey: "updates.auto")
      schedule()
    }
  }
  private let defaults: UserDefaults
  private var window: NSWindow?
  private var timer: Task<Void, Never>?
  private var operation: Task<Void, Never>?
  private var cleanup: Task<Void, Never>?
  private var generation = 0
  private var quitting = false
  private let lookup: (String, String) async throws -> ReleaseUpdate?
  private let prepare: Prepare
  private let requestQuit: @MainActor () -> Void

  init(defaults: UserDefaults = .standard,
       lookup: @escaping (String, String) async throws -> ReleaseUpdate? = ReleaseUpdate.check,
       prepare: @escaping Prepare = { try await $0.prepareInstallation(progress: $1) },
       requestQuit: @escaping @MainActor () -> Void = { UpdateRelaunch.requestQuit() }) {
    self.defaults = defaults
    self.lookup = lookup
    self.prepare = prepare
    self.requestQuit = requestQuit
    automatic = defaults.object(forKey: "updates.auto") as? Bool ?? true
  }

  func schedule() {
    timer?.cancel()
    guard automatic, !quitting else { return }
    let elapsed = Date().timeIntervalSince1970 - defaults.double(forKey: "updates.last")
    let delay = elapsed < 0 ? 5 : max(5, 86400 - elapsed)
    timer = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      guard let self, self.automatic else { return }
      if self.window?.isVisible == true || self.operation != nil {
        self.timer = Task { [weak self] in
          try? await Task.sleep(for: .seconds(300))
          if !Task.isCancelled { self?.schedule() }
        }
      } else { self.check(manual: false) }
    }
  }

  func check(manual: Bool = true) {
    guard !quitting else { return }
    if case .installing = state { return }
    if case .downloading = state { show(); return }
    cancel()
    state = .checking
    if manual { show() }
    defaults.set(Date().timeIntervalSince1970, forKey: "updates.last")
    schedule()
    operation = Task {
      do {
        let result = try await lookup(ReleaseUpdate.defaultSource, Self.installedVersion)
        guard !Task.isCancelled else { return }
        if let release = result {
          state = .available(release)
          if manual || (automatic && defaults.string(forKey: "updates.skipped") != release.version) { show() }
        } else { state = .current }
      } catch {
        guard !Task.isCancelled else { return }
        state = .failed(error.localizedDescription)
      }
      operation = nil
    }
  }

  func install() {
    guard !quitting, case .available(let release) = state else { return }
    cancel()
    state = .downloading(release, 0)
    let token = generation
    operation = Task {
      do {
        let update = try await prepare(release) { [weak self] fraction in
          Task { @MainActor in
            guard let self, self.generation == token, case .downloading(_, let last) = self.state,
              fraction > last else { return }
            self.state = .downloading(release, fraction)
          }
        }
        guard !Task.isCancelled, !quitting, generation == token else { return }
        operation = nil
        state = .installing(release, update)
        window?.standardWindowButton(.closeButton)?.isEnabled = false
        requestQuit()
      } catch {
        guard !Task.isCancelled else { return }
        state = .failed(error.localizedDescription)
      }
      if generation == token { operation = nil }
    }
  }

  func beginQuit() {
    quitting = true
    timer?.cancel()
    if case .downloading = state { cancel() }
  }

  func installPending(relaunch: @MainActor @Sendable (URL) async throws -> Void) async -> Bool {
    // A cancelled extraction still owns a temporary mount. Do not quit until it detaches.
    await cleanup?.value
    cleanup = nil
    guard case .installing(_, let update) = state else { return true }
    guard quitting else { return false }
    do {
      try await update.install(relaunch: relaunch)
      return true
    } catch {
      state = .failed(error.localizedDescription)
      return false
    }
  }

  func quitCancelled(proxyError: String? = nil) {
    quitting = false
    if case .installing(let release, _) = state {
      state = proxyError.map(State.failed) ?? .available(release)
    }
    window?.standardWindowButton(.closeButton)?.isEnabled = true
    schedule()
  }

  func cancel() {
    generation += 1
    operation?.cancel()
    if case .downloading(let release, _) = state {
      let previous = cleanup, cancelled = operation
      cleanup = Task {
        await previous?.value
        await cancelled?.value
      }
      state = .available(release)
    }
    operation = nil
  }

  func close(skipping version: String? = nil) {
    if let version { defaults.set(version, forKey: "updates.skipped") }
    window?.close()
  }

  private func show() {
    if window == nil {
      let panel = NSWindow(contentViewController: NSHostingController(rootView: UpdateView(controller: self)))
      panel.title = "软件更新"
      panel.styleMask = [.titled, .closable]
      panel.isReleasedWhenClosed = false
      panel.delegate = self
      panel.center()
      window = panel
    }
    window?.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    cancel()
    window = nil
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if case .installing = state { return false }
    return true
  }
}
