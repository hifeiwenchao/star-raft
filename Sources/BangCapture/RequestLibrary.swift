import CaptureCore
import SwiftUI

@MainActor final class RequestLibrary: ObservableObject {
  static let shared = RequestLibrary()
  @Published var templates: [String: RequestDraft] = [:]
  @Published var environments: [String: String] = [:]
  @Published var history: [RequestDraft] = []
  struct Collection: Codable {
    var templates: [String: RequestDraft]
    var environments: [String: String]
  }
  func save() throws {
    try LibraryFiles.save(Collection(templates: templates, environments: environments), name: "requests.json", limit: 16 << 20)
  }
  func load() throws {
    guard let content = try LibraryFiles.load(Collection.self, limit: 16 << 20) else { return }
    guard content.templates.count <= 50, content.environments.count <= 50 else { throw RequestDraft.DraftError("接口和环境分别最多 50 项。") }
    for draft in content.templates.values {
      if let value = draft.bodyBase64, Data(base64Encoded: value) == nil { throw RequestDraft.DraftError("请求正文编码无效。") }
    }
    templates = content.templates
    environments = content.environments
  }
  func record(_ draft: RequestDraft) {
    history = Array(([draft] + history.filter { $0 != draft }).prefix(20))
  }
}

struct RequestLibraryBar: View {
  @Binding var fields: RequestDraftFields
  @ObservedObject private var library = RequestLibrary.shared
  @State private var name = ""
  @State private var env = ""
  @State private var variables = ""
  @State private var message = ""
  @State private var expanded = false
  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        Button("从剪贴板导入 cURL") {
          do { fields = RequestDraftFields(draft: try .curl(NSPasteboard.general.string(forType: .string) ?? "")); message = "" }
          catch { message = error.localizedDescription }
        }
        Menu("接口集合") {
          ForEach(library.templates.keys.sorted(), id: \.self) { key in
            Button(key) { if let draft = library.templates[key] { fields = RequestDraftFields(draft: draft); name = key } }
          }
          Divider()
          Button("打开并替换集合与环境…") {
            do { try library.load(); env = ""; variables = ""; name = "" } catch { message = error.localizedDescription }
          }
          Button("导出集合与环境…") { do { try library.save() } catch { message = error.localizedDescription } }
          Button("清空集合") { library.templates = [:] }
        }.fixedSize()
        Menu("重发历史") {
          ForEach(library.history.indices, id: \.self) { i in
            let draft = library.history[i]
            Button(draft.method + " " + String(draft.url.prefix(70))) { fields = RequestDraftFields(draft: draft) }
          }
          Divider()
          Button("清空历史") { library.history = [] }
        }.fixedSize()
        TextField("接口名", text: $name)
        Button("保存") {
          do { library.templates[name] = try fields.makeDraft(validate: false); message = "" }
          catch { message = error.localizedDescription }
        }.disabled(name.isEmpty || (library.templates.count >= 50 && library.templates[name] == nil))
        Button("变量与环境") { expanded.toggle() }
      }
      if expanded {
        HStack {
          Menu("切换环境") {
            ForEach(library.environments.keys.sorted(), id: \.self) { key in
              Button(key) { env = key; variables = library.environments[key] ?? "" }
            }
            Button("清空环境") { library.environments = [:]; variables = ""; env = "" }
          }.fixedSize()
          TextField("环境名称", text: $env).frame(width: 96)
          TextField("JSON，如 {\"baseUrl\":\"https://example.org\"}", text: $variables)
          Button("保存环境") { library.environments[env] = variables }.disabled(env.isEmpty || (library.environments.count >= 50 && library.environments[env] == nil))
          Button("展开变量") {
            do {
              guard variables.utf8.count <= 65536 else { throw RequestDraft.DraftError("环境配置最多 64 KiB。") }
              let map = try JSONDecoder().decode([String: String].self, from: Data(variables.utf8))
              guard map.count <= 128 else { throw RequestDraft.DraftError("每个环境最多 128 项。") }
              var next = fields
              for (key, value) in map.sorted(by: { $0.key < $1.key }) {
                guard !value.contains(where: \.isNewline), !value.contains("{{"), !key.isEmpty else { throw RequestDraft.DraftError("变量不能包含换行或嵌套引用。") }
                let tag = "{{" + key + "}}"
                func expand(_ text: String) throws -> String {
                  let pieces = text.components(separatedBy: tag)
                  guard text.utf8.count + (pieces.count - 1) * value.utf8.count <= 2_097_152 else { throw RequestDraft.DraftError("展开内容过大") }
                  return pieces.joined(separator: value)
                }
                next.url = try expand(next.url)
                next.headerText = try expand(next.headerText)
                if next.mode == .text { next.bodyText = try expand(next.bodyText) }
              }
              if let error = next.templateError { throw RequestDraft.DraftError(error) }
              _ = try next.makeDraft()
              fields = next
              message = "已展开，请核对目标地址和请求头。切换环境前请重新选择模板。"
            } catch { message = error.localizedDescription }
          }
        }
      }
      Text(message.isEmpty ? "用 {{变量名}} 引用环境值。集合和环境可手动导出，最近 20 条重发仅本次运行保留。" : message)
        .font(.caption).foregroundStyle(.secondary)
    }
  }
}
