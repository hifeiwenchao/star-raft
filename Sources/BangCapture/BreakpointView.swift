import CaptureCore
import Combine
import SwiftUI

/// Retained across panel presentations; ended breakpoints are removed even while the panel is closed.
@MainActor
final class BreakpointDraftStore: ObservableObject {
  static let shared = BreakpointDraftStore()
  @Published private(set) var drafts: [String: BreakpointEditDraft] = [:]
  private weak var observedStore: AppStore?
  private var observation: AnyCancellable?

  func observe(_ store: AppStore) {
    guard observedStore !== store else { return }
    observation?.cancel()
    drafts = [:]
    observedStore = store
    observation = store.$pendingBreakpoints.sink { [weak self] pending in
      guard let self else { return }
      let activeIDs = Set(pending.map(\.id))
      var updated = self.drafts.filter { activeIDs.contains($0.key) }
      for breakpoint in pending where updated[breakpoint.id] == nil {
        updated[breakpoint.id] = BreakpointEditDraft(pending: breakpoint)
      }
      self.drafts = updated
    }
  }

  func update(_ draft: BreakpointEditDraft, for id: String) {
    // A late editor update must not resurrect an already ended breakpoint.
    guard drafts[id] != nil else { return }
    drafts[id] = draft
  }
}

struct BreakpointEditDraft {
  var fields: RequestDraftFields?
  var statusCode: String
  let preparationError: String?
  let firstSeen: Date
  private let initialFields: FieldSnapshot?
  private let initialStatus: String

  init(pending: PendingBreakpoint, firstSeen: Date = Date()) {
    self.firstSeen = firstSeen
    statusCode = String(pending.flow.statusCode ?? 200)
    initialStatus = statusCode
    do {
      var flow = pending.flow
      if pending.stage == "response" {
        flow.requestBody = pending.flow.responseBody
        flow.requestHeaders = pending.flow.responseHeaders
        flow.method = "GET"
      }
      let prepared = RequestDraftFields(draft: try RequestDraft(flow: flow, useMappedURL: true))
      fields = prepared
      initialFields = FieldSnapshot(prepared)
      preparationError = nil
    } catch {
      fields = nil
      initialFields = nil
      preparationError = "正文不完整或无法编辑，可选择原样继续或终止。\n" + error.localizedDescription
    }
  }

  var hasUnappliedChanges: Bool {
    fields.map(FieldSnapshot.init) != initialFields || statusCode != initialStatus
  }

  func remainingSeconds(at now: Date) -> Int {
    max(0, Int(ceil(firstSeen.addingTimeInterval(120).timeIntervalSince(now))))
  }

  private struct FieldSnapshot: Equatable {
    let method: String
    let url: String
    let headers: String
    let body: String
    let mode: RequestDraftFields.BodyMode
    init(_ fields: RequestDraftFields) {
      method = fields.method; url = fields.url; headers = fields.headerText
      body = fields.bodyText; mode = fields.mode
    }
  }
}

struct BreakpointView: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @StateObject private var drafts = BreakpointDraftStore.shared
  @State private var selectedID: String?
  private var selected: PendingBreakpoint? {
    store.pendingBreakpoints.first { $0.id == selectedID } ?? store.pendingBreakpoints.first
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("挂起的断点（\(store.pendingBreakpoints.count)）").font(.title2.bold())
        Spacer()
        Button("关闭面板") { dismiss() }
      }
      Text("最多等待 120 秒后自动原样放行；关闭面板不会立即放行。可在顶部「断点」重新打开。")
        .font(.caption).foregroundStyle(.secondary)
      Text("倒计时从本地首次显示断点起估计，实际可能更早结束。")
        .font(.caption).foregroundStyle(.secondary)
      if let selected {
        TimelineView(.periodic(from: .now, by: 1)) { context in
          Picker("挂起请求", selection: Binding(get: { selected.id }, set: { selectedID = $0 })) {
            ForEach(store.pendingBreakpoints) { pending in
              Text(label(for: pending, at: context.date)).tag(pending.id)
            }
          }
        }
        if let draft = drafts.drafts[selected.id] {
          BreakpointEditor(pending: selected, draft: Binding(
            get: { drafts.drafts[selected.id] ?? draft },
            set: { drafts.update($0, for: selected.id) }
          )).id(selected.id)
        } else {
          ProgressView("正在准备断点内容…")
        }
      } else {
        ContentUnavailableView("暂无挂起请求", systemImage: "pause.circle", description: Text("匹配断点规则的新请求到达后会出现在这里。"))
      }
    }.padding(20).frame(width: 800, height: 700)
      .onAppear { drafts.observe(store) }
  }

  private func label(for pending: PendingBreakpoint, at date: Date) -> String {
    let draft = drafts.drafts[pending.id]
    let remaining = draft.map { " · 剩余约 \($0.remainingSeconds(at: date)) 秒（本地估计）" } ?? ""
    let edited = draft?.hasUnappliedChanges == true ? " · 未应用修改" : ""
    return (pending.stage == "request" ? "请求 · " : "响应 · ")
      + InspectorPreview.text(pending.flow.effectiveURL) + edited + remaining
  }
}

private struct BreakpointEditor: View {
  @EnvironmentObject private var store: AppStore
  let pending: PendingBreakpoint
  @Binding var draft: BreakpointEditDraft

  private var isSubmitting: Bool { store.submittingBreakpoints.contains(pending.id) }
  private var fields: Binding<RequestDraftFields> {
    Binding(get: { draft.fields! }, set: { draft.fields = $0 })
  }

  var body: some View {
    let validationError = self.validationError
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(pending.flow.effectiveURL).font(.caption).textSelection(.enabled).lineLimit(2)
        Spacer()
        if draft.hasUnappliedChanges {
          Text("未应用修改").font(.caption.bold()).foregroundStyle(.orange)
        }
      }
      TimelineView(.periodic(from: .now, by: 1)) { context in
        let remaining = draft.remainingSeconds(at: context.date)
        Text(remaining > 0 ? "剩余约 \(remaining) 秒 · 本地估计" : "本地估计等待时间已到，等待引擎确认结束…")
          .font(.caption.monospacedDigit()).foregroundStyle(remaining <= 20 ? .orange : .secondary)
      }
      VStack(alignment: .leading, spacing: 10) {
        if pending.stage == "response" {
          HStack { Text("响应状态码"); TextField("200", text: $draft.statusCode).frame(width: 90) }
        }
        if draft.fields != nil {
          if pending.stage == "request" {
            RequestDraftEditor(fields: fields)
          } else {
            Text("响应头 · 每行 名称: 值").font(.headline)
            TextEditor(text: fields.headerText)
              .font(.system(.body, design: .monospaced)).frame(minHeight: 100).border(.separator)
            HStack {
              Text("响应正文").font(.headline)
              Spacer()
              Picker("正文编码", selection: Binding(get: { draft.fields!.mode }, set: { draft.fields?.switchMode($0) })) {
                Text("文本 (UTF-8)").tag(RequestDraftFields.BodyMode.text)
                Text("Base64").tag(RequestDraftFields.BodyMode.base64)
              }.pickerStyle(.segmented).frame(width: 260)
            }
            TextEditor(text: fields.bodyText)
              .font(.system(.body, design: .monospaced)).frame(minHeight: 140).border(.separator)
            if let modeError = draft.fields?.modeError { Text(modeError).font(.caption).foregroundStyle(.orange) }
          }
          if let error = validationError { Text(error).font(.caption).foregroundStyle(.red) }
        } else {
          Text(draft.preparationError ?? "正在准备断点内容…").foregroundStyle(.secondary)
          Spacer()
        }
      }.disabled(isSubmitting)
      HStack {
        Button("终止请求", role: .destructive) { store.resolveBreakpoint(pending, command: .init(action: "abort")) }
        Spacer()
        Button("原样继续") { store.resolveBreakpoint(pending, command: .init(action: "continue")) }
        Button("应用修改并继续") {
          guard let fields = draft.fields, let request = try? fields.makeDraft() else { return }
          if pending.stage == "request" {
            store.resolveBreakpoint(pending, command: .init(action: "continue", request: request))
          } else if let status = Int(draft.statusCode) {
            store.resolveBreakpoint(pending, command: .init(action: "continue", response: .init(statusCode: status, headers: request.headers, bodyBase64: request.bodyBase64)))
          }
        }.buttonStyle(.borderedProminent).disabled(draft.fields == nil || validationError != nil)
      }.disabled(isSubmitting)
      if isSubmitting {
        ProgressView("等待引擎确认…").controlSize(.small)
      }
    }
  }

  private var validationError: String? {
    guard let fields = draft.fields else { return nil }
    if pending.stage == "response", !(Int(draft.statusCode).map { (200...599).contains($0) } ?? false) { return "响应状态码需为 200–599。" }
    do {
      let request = try fields.makeDraft()
      let command = pending.stage == "request" ? BreakpointCommand(action: "continue", request: request)
        : BreakpointCommand(action: "continue", response: .init(statusCode: Int(draft.statusCode) ?? 200, headers: request.headers, bodyBase64: request.bodyBase64))
      try command.validate()
      return nil
    } catch { return error.localizedDescription }
  }
}
