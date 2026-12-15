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
    case checking, current, available(ReleaseUpdate), downloading(ReleaseUpdate, Double), ready(URL), failed(String)
  }
  @Published private(set) var state = State.checking
  @Published var automatic: Bool {
    didSet {
      defaults.set(automatic, forKey: "updates.auto")
      schedule()
    }
  }
  @Published private(set) var source: String
  private let defaults: UserDefaults
  private var window: NSWindow?
  private var timer: Task<Void, Never>?
  private var operation: Task<Void, Never>?
  private var generation = 0
  private let lookup: (String, String) async throws -> ReleaseUpdate?

  init(defaults: UserDefaults = .standard,
       lookup: @escaping (String, String) async throws -> ReleaseUpdate? = ReleaseUpdate.check) {
    self.defaults = defaults
    self.lookup = lookup
    automatic = defaults.object(forKey: "updates.auto") as? Bool ?? true
    source = defaults.string(forKey: "updates.source") ?? ReleaseUpdate.defaultSource
  }

  func schedule() {
    timer?.cancel()
    guard automatic else { return }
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

  func changeSource(_ value: String) {
    guard ReleaseUpdate.validSource(value) else { return }
    source = value
    defaults.set(value, forKey: "updates.source")
    defaults.removeObject(forKey: "updates.skipped")
    check()
  }

  func check(manual: Bool = true) {
    if case .downloading = state { show(); return }
    cancel()
    state = .checking
    if manual { show() }
    defaults.set(Date().timeIntervalSince1970, forKey: "updates.last")
    schedule()
    operation = Task {
      do {
        let result = try await lookup(source, Self.installedVersion)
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

  func download(_ release: ReleaseUpdate) {
    cancel()
    state = .downloading(release, 0)
    let token = generation
    operation = Task {
      do {
        let file = try await release.download { [weak self] fraction in
          Task { @MainActor in
            guard let self, self.generation == token, case .downloading(_, let last) = self.state,
              fraction > last else { return }
            self.state = .downloading(release, fraction)
          }
        }
        guard !Task.isCancelled else { return }
        state = .ready(file)
        if !NSWorkspace.shared.open(file) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
      } catch {
        guard !Task.isCancelled else { return }
        state = .failed(error.localizedDescription)
      }
      operation = nil
    }
  }

  func cancel() {
    generation += 1
    operation?.cancel()
    operation = nil
    if case .downloading(let release, _) = state { state = .available(release) }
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
}
