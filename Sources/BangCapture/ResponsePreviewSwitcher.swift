import SwiftUI
import CaptureCore

struct ResponsePreviewSwitcher<Original: View>: View {
  let flow: CaptureFlow
  @ObservedObject var rules: DecryptionRules
  let visible: Bool
  @ViewBuilder var original: () -> Original
  @State private var mode = 0

  var body: some View {
    if visible, let rule = rules.matching(flow.url) {
      VStack(spacing: 0) {
        HStack {
          Text("响应").fontWeight(.medium)
          Picker("响应预览", selection: $mode) {
            Text("明文").tag(0)
            Text("原文").tag(1)
            Text("并排").tag(2)
          }.labelsHidden().pickerStyle(.segmented).fixedSize()
          Spacer()
        }.font(.caption).padding(.horizontal, 8).padding(.vertical, 3)
        if mode == 2 { HSplitView { original(); PlaintextPane(flow: flow, rule: rule) } }
        else if mode == 0 { PlaintextPane(flow: flow, rule: rule) } else { original() }
      }.onChange(of: flow.id) { _, _ in mode = 0 }
    } else { original() }
  }
}

private struct PlaintextPane: View {
  let flow: CaptureFlow
  let rule: DecryptionRule
  private struct Input: Hashable {
    let id: String, url: String, method: String, script: String, language: String
    let ended: Double?
    let status: Int?
    let error: String?
    let headers: [Header], responseHeaders: [Header]
    let body: CapturedBody?
  }
  private var input: Input {
    Input(id: flow.id, url: flow.url, method: flow.method, script: rule.script, language: rule.language,
      ended: flow.endedAt, status: flow.statusCode, error: flow.error, headers: flow.requestHeaders,
      responseHeaders: flow.responseHeaders, body: flow.responseBody)
  }
  private struct Result {
    let input: Input
    let text: String
    let json: JSONInspection?
    let failed: Bool
  }
  @State private var result: Result?
  @State private var tree = true
  var body: some View {
    Group {
      if let end = flow.captureEndReason {
        Text("\(end.description)，未录制完整响应。").foregroundStyle(.secondary)
      } else if flow.endedAt == nil {
        Text("等待响应完成…").foregroundStyle(.secondary)
      } else if let result, result.input == input {
        if result.failed {
          Text(result.text).foregroundStyle(.red).textSelection(.enabled).padding(8)
        } else if let json = result.json {
          VStack(alignment: .leading, spacing: 2) {
            Picker("明文格式", selection: $tree) {
              Text("JSON 树").tag(true)
              Text("文本").tag(false)
            }.pickerStyle(.segmented).labelsHidden().fixedSize().padding(.leading, 8)
            if tree {
              JSONTreeTable(nodes: json.nodes, sourceText: result.text)
            } else {
              InspectorTextPane(text: result.text, sourceID: flow.id, allowsFullContent: true)
            }
          }
        } else {
          InspectorTextPane(text: result.text, sourceID: flow.id, allowsFullContent: true)
        }
      } else { ProgressView("正在解密…").controlSize(.small) }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
      .task(id: input) {
        let key = input
        result = nil
        guard flow.captureEndReason == nil, flow.endedAt != nil else { return }
        do {
          let text = try await PythonDecryption.run(script: rule.script, flow: flow, language: rule.language)
          let json = await Task.detached(priority: .utility) { JSONInspection.parse(text) }.value
          if !Task.isCancelled { result = Result(input: key, text: text, json: json, failed: false) }
        } catch {
          if !Task.isCancelled { result = Result(input: key, text: error.localizedDescription, json: nil, failed: true) }
        }
      }
  }
}
