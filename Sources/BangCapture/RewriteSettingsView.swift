import CaptureCore
import SwiftUI

struct RewriteSettingsView: View {
  @Binding var rules: [RewriteRule]
  @State private var selected: String?
  @State private var editor: RewriteRule?
  private var index: Int? { rules.firstIndex { $0.id == selected } }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("按原始 URL 匹配。头和参数在发送前改写，JSON 字段按列表顺序处理。")
        .font(.caption).foregroundStyle(.secondary)
      Table(rules, selection: $selected) {
        TableColumn("启用") { rule in
          Toggle("启用规则", isOn: Binding(
            get: { rules.first { $0.id == rule.id }?.enabled ?? false },
            set: { enabled in
              if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index].enabled = enabled }
            })).labelsHidden()
        }.width(40)
        TableColumn("匹配位置") { Text($0.location).lineLimit(1) }
        TableColumn("阶段") { Text($0.stage == .request ? "请求" : "响应") }.width(45)
        TableColumn("操作") { Text($0.action == .set ? "设置" : "删除") }.width(45)
        TableColumn("字段") { Text("\($0.target.label) · \($0.key)").lineLimit(1) }
      }.alternatingRowBackgrounds(.enabled)
      HStack {
        Button("新增…") { editor = RewriteRule() }
        Button("编辑…") { if let index { editor = rules[index] } }.disabled(index == nil)
        Button("删除") { if let index { rules.remove(at: index); selected = nil } }.disabled(index == nil)
        Spacer()
        Button("上移") { move(-1) }.disabled(!canMove(-1))
        Button("下移") { move(1) }.disabled(!canMove(1))
      }
    }.sheet(item: $editor) { rule in
      RewriteEditor(rule: rule) { updated in
        if let index = rules.firstIndex(where: { $0.id == updated.id }) { rules[index] = updated }
        else { rules.append(updated) }
        selected = updated.id
      }
    }
  }
  private func canMove(_ offset: Int) -> Bool { index.map { rules.indices.contains($0 + offset) } ?? false }
  private func move(_ offset: Int) {
    guard let index, canMove(offset) else { return }
    rules.swapAt(index, index + offset)
  }
}

private extension RewriteRule.Target {
  var label: String {
    switch self { case .header: return "Header"; case .query: return "查询参数"; case .json: return "JSON" }
  }
}

private struct RewriteEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State var rule: RewriteRule
  let onSave: (RewriteRule) -> Void
  @State private var error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Rewrite · 改写规则").font(.headline)
      Form {
        TextField("匹配位置", text: $rule.location, prompt: Text("https://api.example.com/v1/*"))
        Picker("阶段", selection: $rule.stage) {
          Text("请求").tag(RewriteRule.Stage.request)
          Text("响应").tag(RewriteRule.Stage.response)
        }.pickerStyle(.segmented)
        Picker("目标", selection: $rule.target) {
          ForEach(RewriteRule.Target.allCases.filter { rule.stage == .request || $0 != .query }, id: \.self) {
            Text($0.label).tag($0)
          }
        }
        Picker("操作", selection: $rule.action) {
          Text("设置").tag(RewriteRule.Action.set)
          Text("删除").tag(RewriteRule.Action.remove)
        }.pickerStyle(.segmented)
        TextField(rule.target == .json ? "JSON Pointer" : "名称", text: $rule.key,
                  prompt: Text(rule.target == .json ? "/data/status" : rule.target == .query ? "page" : "X-Debug"))
        if rule.action == .set {
          TextField(rule.target == .json ? "JSON 值" : "值", text: $rule.value, axis: .vertical)
            .lineLimit(1...6)
        }
      }.textFieldStyle(.roundedBorder)
      if rule.target == .json {
        Text("仅处理完整 JSON 正文（最多 1 MiB）。父路径须已存在，字符串值需加双引号。")
          .font(.caption).foregroundStyle(.secondary)
      }
      if let error { Text(error).font(.caption).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("完成") {
          do {
            try ProxySettings(rewrites: [rule]).validate()
            onSave(rule)
            dismiss()
          } catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction)
      }
    }.padding(20).frame(width: 540)
      .onChange(of: rule.stage) { _, stage in if stage == .response && rule.target == .query { rule.target = .header } }
  }
}
