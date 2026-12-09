import CaptureCore
import SwiftUI

struct RuleEnvironmentPicker: View {
  @Binding var settings: ProxySettings
  @State private var operation: Operation?
  @State private var confirmDelete = false

  enum Operation: String, Identifiable {
    case create = "新建环境", copy = "复制当前环境", rename = "重命名环境"
    var id: Self { self }
  }

  var body: some View {
    Menu {
      ForEach(settings.environmentNames, id: \.self) { name in
        Button { settings.selectEnvironment(name) } label: {
          if name == settings.environmentName { Label(name, systemImage: "checkmark") }
          else { Text(name) }
        }
      }
      Divider()
      Button("新建空环境…") { operation = .create }
      Button("复制当前环境…") { operation = .copy }
      Button("重命名…") { operation = .rename }
      Button("删除当前环境…", role: .destructive) { confirmDelete = true }
        .disabled(settings.environmentNames.count < 2)
    } label: {
      Text("环境 · \(settings.environmentName)").lineLimit(1)
    }.frame(maxWidth: 190)
      .sheet(item: $operation) { op in
        RuleEnvironmentNameEditor(operation: op, settings: $settings)
      }
      .alert("删除环境「\(settings.environmentName)」？", isPresented: $confirmDelete) {
        Button("删除", role: .destructive) { settings.deleteCurrentEnvironment() }
        Button("取消", role: .cancel) {}
      } message: { Text("保存后将移除此环境及其中的所有规则。") }
  }
}

private struct RuleEnvironmentNameEditor: View {
  let operation: RuleEnvironmentPicker.Operation
  @Binding var settings: ProxySettings
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(operation.rawValue).font(.headline)
      TextField("环境名称", text: $name)
      if let error { Text(error).font(.caption).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("完成") {
          do {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            switch operation {
            case .rename: try settings.renameEnvironment(trimmed)
            case .create, .copy: try settings.createEnvironment(trimmed, copyingCurrent: operation == .copy)
            }
            dismiss()
          } catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction)
      }
    }.padding(20).frame(width: 340)
      .onAppear {
        if operation == .rename { name = settings.environmentName }
        if operation == .copy { name = settings.environmentName + " 副本" }
      }
  }
}
