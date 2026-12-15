import CaptureCore
import Foundation
import SwiftUI

@MainActor
final class DecryptionRules: ObservableObject {
  @Published private(set) var rules: [DecryptionRule] = []
  @Published private(set) var loadError: String?
  private let file: DecryptionRuleFile
  private var locations: [DecryptionLocation] = []

  init(directory: URL) {
    file = DecryptionRuleFile(directory: directory)
    do { try install(file.read()) }
    catch { loadError = error.localizedDescription }
  }

  private func install(_ list: [DecryptionRule]) throws {
    locations = try list.map { try DecryptionLocation($0.location) }
    rules = list
  }

  func save(_ list: [DecryptionRule]) throws {
    try file.save(list)
    try install(list)
    loadError = nil
  }

  func matching(_ url: String) -> DecryptionRule? {
    guard let location = URLComponents(string: url) else { return nil }
    return rules.indices.first { rules[$0].enabled && locations[$0].matches(location) }.map { rules[$0] }
  }
}

struct DecryptionRulesView: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var store: DecryptionRules
  let initialURL: String?
  let sample: CaptureFlow?
  @State private var selected: UUID?
  @State private var editor: DecryptionRule?
  @State private var deletion: DecryptionRule?
  @State private var error: String?
  @State private var opened = false
  private var index: Int? { store.rules.firstIndex { $0.id == selected } }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("响应解密").font(.headline)
        Spacer()
        Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      Text("按原始 URL 依次匹配，第一条启用的规则用于明文预览。")
        .font(.callout).foregroundStyle(.secondary)
      Table(store.rules, selection: $selected) {
        TableColumn("启用") { rule in
          Toggle("启用规则", isOn: Binding(get: { rule.enabled }, set: { enabled in
            var list = store.rules
            guard let i = list.firstIndex(where: { $0.id == rule.id }) else { return }
            list[i].enabled = enabled
            persist(list)
          })).labelsHidden()
        }.width(44)
        TableColumn("域名或路径") { rule in Text(verbatim: rule.location).lineLimit(1).help(rule.location) }
        TableColumn("脚本语言") { rule in Text(rule.language == "javascript" ? "JavaScript" : "Python") }.width(86)
      }.alternatingRowBackgrounds(.enabled)
      if let message = error ?? store.loadError { Text(message).font(.caption).foregroundStyle(.red) }
      HStack {
        Button("新增…") { editor = DecryptionRule(location: initialURL.map(DecryptionRule.suggestedLocation) ?? "") }
        Button("编辑…") { if let index { editor = store.rules[index] } }.disabled(index == nil)
        Button("删除…") { if let index { deletion = store.rules[index] } }.disabled(index == nil)
        Spacer()
        Menu("文件") {
          Button("导入为停用规则…") {
            do {
              guard let list = try LibraryFiles.load([DecryptionRule].self, limit: 2 << 20) else { return }
              try DecryptionRuleFile.validate(list)
              persist(store.rules + list.map { DecryptionRule(enabled: false, location: $0.location, language: $0.language, script: $0.script) })
            } catch { self.error = error.localizedDescription }
          }
          Button("导出规则…") {
            do { try LibraryFiles.save(store.rules, name: "decryption.json", limit: 2 << 20) }
            catch { self.error = error.localizedDescription }
          }
        }.fixedSize()
        Button("上移") { move(-1) }.disabled(!canMove(-1))
        Button("下移") { move(1) }.disabled(!canMove(1))
      }
    }.padding(18).frame(width: 650, height: 420)
      .onAppear {
        guard !opened else { return }
        opened = true
        if let initialURL {
          let location = DecryptionRule.suggestedLocation(for: initialURL)
          let existing = store.rules.first { $0.location == location }
          editor = existing ?? DecryptionRule(location: location)
        }
      }
      .sheet(item: $editor) { rule in
        DecryptionRuleEditor(rule: rule, sample: sample) { updated in
          var list = store.rules
          if let i = list.firstIndex(where: { $0.id == updated.id }) { list[i] = updated }
          else { list.append(updated) }
          try store.save(list)
          selected = updated.id
          error = nil
        }
      }
      .alert("删除所选解密规则？", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })) {
        Button("删除", role: .destructive) {
          guard let deletion else { return }
          persist(store.rules.filter { $0.id != deletion.id })
        }
        Button("取消", role: .cancel) {}
      }
  }

  private func canMove(_ delta: Int) -> Bool { index.map { store.rules.indices.contains($0 + delta) } ?? false }
  private func move(_ delta: Int) {
    guard let index, canMove(delta) else { return }
    var list = store.rules
    list.swapAt(index, index + delta)
    persist(list)
  }
  private func persist(_ list: [DecryptionRule]) {
    do { try store.save(list); error = nil } catch { self.error = error.localizedDescription }
  }
}

private struct DecryptionRuleEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State var rule: DecryptionRule
  let sample: CaptureFlow?
  let onSave: (DecryptionRule) throws -> Void
  @State private var result: String?
  @State private var error: String?
  @State private var task: Task<Void, Never>?
  @State private var testing = false

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack {
        Text("编辑解密规则").font(.headline)
        Spacer()
        Toggle("启用", isOn: $rule.enabled)
      }
      TextField("域名或地址，例如 https://api.example.com/v1/*", text: $rule.location)
      Picker("脚本语言", selection: $rule.language) {
        Text("Python · PyCryptodome").tag("python")
        Text("JavaScript · CryptoJS").tag("javascript")
      }.pickerStyle(.segmented)
      HStack {
        Menu("替换为模板") {
          Button("默认模板") { rule.script = rule.language == "python" ? DecryptionRule.pythonTemplate : DecryptionRule.javascriptTemplate }
          Button("UTF-8 文本") { rule.script = rule.language == "python" ? "def decrypt(body, context):\n    return body.decode('utf-8')" : "function decrypt(body, context) { return context.bodyText; }" }
          Button("Base64 文本") { rule.script = rule.language == "python" ? "import base64\ndef decrypt(body, context):\n    return base64.b64decode(body).decode('utf-8')" : "function decrypt(body, context) { return CryptoJS.enc.Base64.parse(context.bodyText).toString(CryptoJS.enc.Utf8); }" }
        }.fixedSize()
        Text("脚本可读取请求头和响应，Python 可访问本机资源。仅运行已审查的代码。").font(.caption).foregroundStyle(.orange)
      }
      Text("decrypt(body, context) 可返回明文或 JSON。context 提供 url、method，以及由 name/value 组成的 requestHeaders、responseHeaders 列表。")
        .font(.caption).foregroundStyle(.secondary)
      TextEditor(text: $rule.script).font(.body.monospaced()).border(.secondary.opacity(0.35))
      if let sample {
        Text("试运行样本 · " + sample.url).lineLimit(1).truncationMode(.middle).help(sample.url)
          .font(.caption).foregroundStyle(.secondary)
      }
      if let result {
        ScrollView { Text(verbatim: result).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
          .font(.caption.monospaced()).frame(maxHeight: 80)
      }
      if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
      HStack {
        Button(testing ? "试运行中…" : "用当前响应试运行") { runSample() }
          .disabled(sample == nil || testing)
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("保存规则") {
          do { try onSave(rule); dismiss() } catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction)
      }
    }.padding(18).frame(width: 680, height: 510)
      .onChange(of: rule.language) { old, new in
        let previousTemplate = old == "javascript" ? DecryptionRule.javascriptTemplate : DecryptionRule.pythonTemplate
        if rule.script == previousTemplate {
          rule.script = new == "javascript" ? DecryptionRule.javascriptTemplate : DecryptionRule.pythonTemplate
        }
      }
      .onChange(of: rule) { _, _ in resetTest() }
      .onDisappear { resetTest() }
  }

  private func resetTest() {
    task?.cancel()
    task = nil
    testing = false
    result = nil
    error = nil
  }

  private func runSample() {
    guard let sample else { return }
    resetTest()
    do {
      try DecryptionRuleFile.validate([rule])
      guard let url = URLComponents(string: sample.url), try DecryptionLocation(rule.location).matches(url) else {
        error = "此规则与当前样本的原始 URL 不匹配。"
        return
      }
    } catch { self.error = error.localizedDescription; return }
    let draft = rule
    testing = true
    task = Task {
      do {
        let started = ContinuousClock.now
        let text = try await PythonDecryption.run(script: draft.script, flow: sample, language: draft.language)
        guard !Task.isCancelled else { return }
        let preview = TextPreview.make(text, maxBytes: 8192, lineBytes: 1000, maxLines: 60)
        result = "试运行耗时 " + started.duration(to: .now).formatted(.units(allowed: [.milliseconds])) + "\n" + preview.text + (preview.truncated ? "\n…（仅显示试运行预览）" : "")
      } catch {
        guard !Task.isCancelled else { return }
        self.error = error.localizedDescription
      }
      testing = false
      task = nil
    }
  }
}
