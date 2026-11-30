import CaptureCore
import SwiftUI

struct BreakpointView: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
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
      if let selected {
        Picker("挂起请求", selection: Binding(get: { selected.id }, set: { selectedID = $0 })) {
          ForEach(store.pendingBreakpoints) { pending in
            Text((pending.stage == "request" ? "请求 · " : "响应 · ") + InspectorPreview.text(pending.flow.effectiveURL)).tag(pending.id)
          }
        }
        BreakpointEditor(pending: selected).id(selected.id)
      } else {
        ContentUnavailableView("暂无挂起请求", systemImage: "pause.circle", description: Text("匹配断点规则的新请求到达后会出现在这里。"))
      }
    }.padding(20).frame(width: 800, height: 660)
  }
}

private struct BreakpointEditor: View {
  @EnvironmentObject private var store: AppStore
  let pending: PendingBreakpoint
  @State private var fields: RequestDraftFields?
  @State private var statusCode = "200"
  @State private var preparationError: String?

  var body: some View {
    let validationError = self.validationError
    VStack(alignment: .leading, spacing: 10) {
      Text(pending.flow.effectiveURL).font(.caption).textSelection(.enabled).lineLimit(2)
      if pending.stage == "response" {
        HStack { Text("响应状态码"); TextField("200", text: $statusCode).frame(width: 90) }
      }
      if fields != nil {
        if pending.stage == "request" {
          RequestDraftEditor(fields: Binding(get: { fields! }, set: { fields = $0 }))
        } else {
          Text("响应头 · 每行 名称: 值").font(.headline)
          TextEditor(text: Binding(get: { fields!.headerText }, set: { fields?.headerText = $0 }))
            .font(.system(.body, design: .monospaced)).frame(minHeight: 100).border(.separator)
          HStack {
            Text("响应正文").font(.headline)
            Spacer()
            Picker("正文编码", selection: Binding(get: { fields!.mode }, set: { fields?.switchMode($0) })) {
              Text("文本 (UTF-8)").tag(RequestDraftFields.BodyMode.text)
              Text("Base64").tag(RequestDraftFields.BodyMode.base64)
            }.pickerStyle(.segmented).frame(width: 260)
          }
          TextEditor(text: Binding(get: { fields!.bodyText }, set: { fields?.bodyText = $0 }))
            .font(.system(.body, design: .monospaced)).frame(minHeight: 140).border(.separator)
          if let modeError = fields?.modeError { Text(modeError).font(.caption).foregroundStyle(.orange) }
        }
        if let error = validationError { Text(error).font(.caption).foregroundStyle(.red) }
      } else {
        Text(preparationError ?? "正在准备断点内容…").foregroundStyle(.secondary)
        Spacer()
      }
      HStack {
        Button("终止请求", role: .destructive) { store.resolveBreakpoint(pending, command: .init(action: "abort")) }
        Spacer()
        Button("原样继续") { store.resolveBreakpoint(pending, command: .init(action: "continue")) }
        Button("应用修改并继续") {
          guard let fields, let draft = try? fields.makeDraft() else { return }
          if pending.stage == "request" {
            store.resolveBreakpoint(pending, command: .init(action: "continue", request: draft))
          } else if let status = Int(statusCode) {
            store.resolveBreakpoint(pending, command: .init(action: "continue", response: .init(statusCode: status, headers: draft.headers, bodyBase64: draft.bodyBase64)))
          }
        }.buttonStyle(.borderedProminent).disabled(fields == nil || validationError != nil)
      }.disabled(store.submittingBreakpoints.contains(pending.id))
      if store.submittingBreakpoints.contains(pending.id) {
        ProgressView("等待引擎确认…").controlSize(.small)
      }
    }
    .onAppear {
      do {
        if pending.stage == "request" {
          fields = RequestDraftFields(draft: try RequestDraft(flow: pending.flow, useMappedURL: true))
        } else {
          var responseFlow = pending.flow
          responseFlow.requestBody = pending.flow.responseBody
          responseFlow.requestHeaders = pending.flow.responseHeaders
          responseFlow.method = "GET"
          fields = RequestDraftFields(draft: try RequestDraft(flow: responseFlow, useMappedURL: true))
          statusCode = String(pending.flow.statusCode ?? 200)
        }
      } catch { preparationError = "正文不完整或无法编辑，可选择原样继续或终止。\n" + error.localizedDescription }
    }
  }

  private var validationError: String? {
    guard let fields else { return nil }
    if pending.stage == "response", !(Int(statusCode).map { (200...599).contains($0) } ?? false) { return "响应状态码需为 200–599。" }
    do {
      let draft = try fields.makeDraft()
      let command = pending.stage == "request" ? BreakpointCommand(action: "continue", request: draft)
        : BreakpointCommand(action: "continue", response: .init(statusCode: Int(statusCode) ?? 200, headers: draft.headers, bodyBase64: draft.bodyBase64))
      try command.validate()
      return nil
    } catch { return error.localizedDescription }
  }
}
