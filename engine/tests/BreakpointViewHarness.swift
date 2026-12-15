import AppKit
import CaptureCore
import Combine
import SwiftUI

// Isolated UI host: no engine, replay client, AppStore startup, or system proxy.
@MainActor final class AppStore: ObservableObject {
  @Published var pendingBreakpoints: [PendingBreakpoint] = []
  @Published var submittingBreakpoints: Set<String> = []
  func resolveBreakpoint(_ pending: PendingBreakpoint, command: BreakpointCommand) {
    submittingBreakpoints.insert(pending.id)
  }
}
enum InspectorPreview { static func text(_ value: String) -> String { value } }

@main struct BreakpointViewHarness {
  @MainActor static func main() throws {
    _ = NSApplication.shared
    let store = AppStore()
    let drafts = BreakpointDraftStore()
    drafts.observe(store)
    let request = pending(stage: "request")
    let response = pending(stage: "response")
    store.pendingBreakpoints = [request, response]
    precondition(drafts.drafts.count == 2)
    let firstSeen = drafts.drafts[request.id]!.firstSeen
    var requestDraft = drafts.drafts[request.id]!
    var template = requestDraft.fields!
    template.headerText = "X-Test: {{name}}"
    precondition(template.templateError != nil && template.validationError == nil)
    template.headerText = "X-Test: expanded"
    precondition(template.templateError == nil)
    requestDraft.fields!.method = "PATCH"
    requestDraft.fields!.headerText = "X-Test: edited"
    requestDraft.fields!.bodyText = "unsent request"
    drafts.update(requestDraft, for: request.id)
    var responseDraft = drafts.drafts[response.id]!
    responseDraft.statusCode = "202"
    responseDraft.fields!.bodyText = "unsent response"
    drafts.update(responseDraft, for: response.id)
    precondition(drafts.drafts[request.id]!.hasUnappliedChanges)
    precondition(drafts.drafts[response.id]!.hasUnappliedChanges)
    // A new pending event and view reconstruction must preserve all existing edits.
    store.pendingBreakpoints = [response, request, pending(stage: "request")]
    precondition(drafts.drafts[request.id]!.fields!.method == "PATCH")
    precondition(drafts.drafts[request.id]!.fields!.headerText == "X-Test: edited")
    precondition(drafts.drafts[request.id]!.fields!.bodyText == "unsent request")
    precondition(drafts.drafts[response.id]!.statusCode == "202")
    precondition(drafts.drafts[response.id]!.fields!.bodyText == "unsent response")
    precondition(drafts.drafts[request.id]!.firstSeen == firstSeen)
    precondition(drafts.drafts[request.id]!.remainingSeconds(at: firstSeen.addingTimeInterval(35)) == 85)
    precondition(drafts.drafts[request.id]!.remainingSeconds(at: firstSeen.addingTimeInterval(130)) == 0)
    let host = NSHostingView(rootView: BreakpointView().environmentObject(store))
    host.frame = NSRect(x: 0, y: 0, width: 800, height: 660)
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    store.submittingBreakpoints = [response.id]
    host.layoutSubtreeIfNeeded()
    guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("No native UI bitmap") }
    host.cacheDisplay(in: host.bounds, to: bitmap)
    precondition(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
    // The subscription survives disappearance of the panel and removes ended drafts.
    store.pendingBreakpoints.removeAll { $0.id == request.id }
    precondition(drafts.drafts[request.id] == nil)
    precondition(drafts.drafts[response.id] != nil)
    store.pendingBreakpoints = []
    precondition(drafts.drafts.isEmpty)
    print("PASS isolated NSHostingView rendering; per-ID request/response drafts, dirty flags, countdown and end cleanup")
  }

  static func pending(stage: String) -> PendingBreakpoint {
    let flow = CaptureFlow(id: UUID().uuidString, url: "https://example.test/" + stage, method: "POST", scheme: "https", host: "example.test", path: "/" + stage, port: 443, httpVersion: "HTTP/1.1", startedAt: 0, endedAt: nil, statusCode: 201, reason: nil, requestHeaders: [], responseHeaders: [], requestBody: nil, responseBody: nil, error: nil)
    return PendingBreakpoint(event: .init(type: "breakpoint", flow: flow, breakpointID: UUID().uuidString, breakpointStage: stage))!
  }
}
