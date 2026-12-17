import AppKit
import CaptureCore
import Foundation

@main struct DebugAppHarness {
  @MainActor static func wait(_ label: String, until predicate: () -> Bool) async throws {
    for _ in 0..<400 {
      if predicate() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    throw NSError(domain: "Harness", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out: " + label])
  }
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    let args = CommandLine.arguments
    let directory = URL(fileURLWithPath: args[5], isDirectory: true)
    let preferences = UserDefaults(suiteName: args[6])!
    preferences.set(Int(args[1])!, forKey: "proxyPort")
    let store = AppStore(preferences: preferences, certificateDirectory: directory)
    precondition(store.port == Int(args[1]))
    defer { store.shutdown() }
    store.enginePath = args[2]
    let url = args[3] + "/echo"
    try await wait("startup recovery") { !store.localCaptureBusy }
    precondition(store.saveProxySettings(.init(breakpoints: [.init(location: url, onRequest: true, onResponse: true)])))
    store.start()
    try await wait("engine ready") { store.state == .running }
    try await wait("rule load acknowledgment") { store.proxySettingsLoadState == .loaded }
    store.replayRequest(.init(method: "POST", url: url, headers: [.init(name: "Content-Type", value: "text/plain")], bodyBase64: Data("original".utf8).base64EncodedString()))
    try await wait("request breakpoint") { store.pendingBreakpoints.contains { $0.stage == "request" } }
    let request = store.pendingBreakpoints.first { $0.stage == "request" }!
    let edited = RequestDraft(method: "POST", url: args[4] + "/edited", headers: [.init(name: "Content-Type", value: "text/plain"), .init(name: "Host", value: "edited-virtual.test")], bodyBase64: Data("request-edit".utf8).base64EncodedString())
    store.resolveBreakpoint(request, command: .init(action: "continue", request: edited))
    precondition(store.pendingBreakpoints.contains { $0.id == request.id }, "must keep pending until engine acknowledges")
    precondition(store.submittingBreakpoints.contains(request.id))
    // A second action before acknowledgment must not overwrite the first command.
    store.resolveBreakpoint(request, command: .init(action: "abort"))
    try await wait("response breakpoint") { store.pendingBreakpoints.contains { $0.stage == "response" } }
    let response = store.pendingBreakpoints.first { $0.stage == "response" }!
    precondition(response.flow.responseBody?.text == "request-edit")
    store.resolveBreakpoint(response, command: .init(action: "continue", response: .init(statusCode: 202, headers: [.init(name: "Content-Type", value: "text/plain")], bodyBase64: Data("response-edit".utf8).base64EncodedString())))
    try await wait("replay completed") { !store.isReplayingRequest && store.pendingBreakpoints.isEmpty }
    try await wait("updated captured response") { store.flows.contains { $0.statusCode == 202 && $0.responseBody?.text == "response-edit" } }
    let navigation = store.sessionTree
    precondition(store.visibleTree === navigation)
    store.search = "absent-" + UUID().uuidString
    precondition(store.visibleTree.roots.isEmpty && store.sessionTree === navigation)
    store.search = ""
    precondition(store.visibleTree === navigation && navigation.flowIDs.contains(request.flow.id))
    precondition(store.submittingBreakpoints.isEmpty)
    store.replayRequest(.init(method: "POST", url: url + "?aborted=1", bodyBase64: Data("must-not-reach-server".utf8).base64EncodedString()))
    try await wait("abort breakpoint") { store.pendingBreakpoints.contains { $0.stage == "request" } }
    let aborted = store.pendingBreakpoints.first { $0.stage == "request" }!
    store.resolveBreakpoint(aborted, command: .init(action: "abort"))
    try await wait("abort finished") { !store.isReplayingRequest && store.pendingBreakpoints.isEmpty }
    try await wait("captured abort error") { store.flows.contains { $0.url.contains("aborted=1") && $0.error != nil } }
    let beforePause = store.flows.count
    store.paused = true
    store.replayRequest(.init(method: "POST", url: args[4] + "/paused", bodyBase64: Data("forward".utf8).base64EncodedString()))
    try await wait("paused request forwarded") { !store.isReplayingRequest }
    try await Task.sleep(for: .milliseconds(300))
    precondition(store.flows.count == beforePause)
    store.paused = false
    for _ in 0..<2 {
      store.replayRequest(.init(method: "POST", url: args[4] + "/resumed", bodyBase64: Data("again".utf8).base64EncodedString()))
      try await wait("resumed request forwarded") { !store.isReplayingRequest }
    }
    try await wait("resumed capture") { store.flows.count == beforePause + 2 }
    store.collapseDuplicates = true
    precondition(store.visibleTree.flowIDs.count == beforePause + 1)
    precondition(store.filteredFlows.count == beforePause + 2)
    store.collapseDuplicates = false
    precondition(store.visibleTree.flowIDs.count == beforePause + 2)
    store.stop()
    try await wait("engine stop") { store.state == .stopped }
    precondition(preferences.string(forKey: "enginePath") == args[2])
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    precondition(!files.contains { $0.hasPrefix("commands-") })
    print("PASS actual AppStore→ReplayClient→CaptureEngine breakpoints→atomic commands→edited request/response and acknowledgment cleanup")
  }
}
