import SwiftUI
import CaptureCore

/// Sending is deliberately available only through the explicit action button.
struct RequestEditorView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var fields: RequestDraftFields
  let title: String
  let sendTitle: String
  let onSend: (RequestDraft) -> Void

  init(draft: RequestDraft, title: String = "编辑并重发", sendTitle: String = "发送请求", onSend: @escaping (RequestDraft) -> Void) {
    _fields = State(initialValue: RequestDraftFields(draft: draft))
    self.title = title
    self.sendTitle = sendTitle
    self.onSend = onSend
  }

  var body: some View {
    let validationError = fields.templateError ?? fields.validationError
    VStack(alignment: .leading, spacing: 14) {
      Text(title).font(.title2.bold())
      RequestLibraryBar(fields: $fields)
      RequestDraftEditor(fields: $fields)
      if let error = validationError {
        Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
      }
      Text("请求将通过当前星舟代理发送，使用当前映射和断点规则。发送可能改变服务器数据。")
        .font(.caption).foregroundStyle(.secondary)
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(sendTitle) {
          guard let draft = try? fields.makeDraft() else { return }
          onSend(draft)
          dismiss()
        }
        .buttonStyle(.borderedProminent)
        .disabled(validationError != nil)
      }
    }
    .padding(20)
    .frame(minWidth: 680, idealWidth: 780, minHeight: 600)
  }
}

/// Shared request form used by replay and paused request editing.
struct RequestDraftEditor: View {
  @Binding var fields: RequestDraftFields

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        TextField("方法", text: $fields.method).frame(width: 90)
        TextField("https://example.com/path", text: $fields.url)
      }
      Text("请求头 · 每行 名称: 值，支持重复请求头").font(.headline)
      TextEditor(text: $fields.headerText)
        .font(.system(.body, design: .monospaced))
        .frame(minHeight: 100, idealHeight: 150)
        .border(.separator)
      HStack {
        Text("请求正文").font(.headline)
        Spacer()
        Picker("正文编码", selection: Binding(get: { fields.mode }, set: { fields.switchMode($0) })) {
          Text("文本 (UTF-8)").tag(RequestDraftFields.BodyMode.text)
          Text("Base64").tag(RequestDraftFields.BodyMode.base64)
        }.pickerStyle(.segmented).frame(width: 260)
      }
      TextEditor(text: $fields.bodyText)
        .font(.system(.body, design: .monospaced))
        .frame(minHeight: 160, idealHeight: 230)
        .border(.separator)
      if let message = fields.modeError {
        Text(message).font(.caption).foregroundStyle(.orange)
      }
      Text("Content-Length 和 Transfer-Encoding 将在发送时重新计算。二进制正文请使用 Base64。")
        .font(.caption).foregroundStyle(.secondary)
    }
    .textFieldStyle(.roundedBorder)
  }
}

struct RequestDraftFields {
  enum BodyMode: Hashable { case text, base64 }
  var method: String
  var url: String
  var headerText: String
  var bodyText: String
  private(set) var mode: BodyMode
  private(set) var modeError: String?
  private var hadBody: Bool

  init(draft: RequestDraft) {
    method = draft.method
    url = draft.url
    headerText = RequestDraft.headerText(draft.headers)
    hadBody = draft.bodyBase64 != nil
    let data = draft.bodyBase64.flatMap { Data(base64Encoded: $0) } ?? Data()
    if let text = String(data: data, encoding: .utf8), !text.contains("\0") {
      mode = .text
      bodyText = text
    } else {
      mode = .base64
      bodyText = draft.bodyBase64 ?? ""
    }
  }

  mutating func switchMode(_ newMode: BodyMode) {
    guard newMode != mode else { return }
    modeError = nil
    if newMode == .base64 {
      bodyText = Data(bodyText.utf8).base64EncodedString()
    } else {
      guard let data = Data(base64Encoded: bodyText), let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
        modeError = "正文包含非 UTF-8 字节或 NUL，继续使用 Base64 可完整保留数据。"
        return
      }
      bodyText = text
    }
    mode = newMode
  }

  func makeDraft(validate: Bool = true) throws -> RequestDraft {
    let encoded = mode == .text ? Data(bodyText.utf8).base64EncodedString() : bodyText
    let draft = RequestDraft(method: method, url: url, headers: try RequestDraft.parseHeaders(headerText), bodyBase64: hadBody || !bodyText.isEmpty ? encoded : nil)
    if validate {
      try draft.validate()
    }
    return draft
  }

  // Only the request library interprets placeholders. Breakpoints may contain literal braces.
  var templateError: String? {
    for text in [url, headerText, mode == .text ? bodyText : ""] {
      if let start = text.range(of: "{{"), text[start.upperBound...].contains("}}") {
        return "请求中还有未展开的变量，请在「变量与环境」中补齐并展开。"
      }
    }
    return nil
  }

  var validationError: String? {
    do { _ = try makeDraft(); return nil }
    catch { return error.localizedDescription }
  }
}
