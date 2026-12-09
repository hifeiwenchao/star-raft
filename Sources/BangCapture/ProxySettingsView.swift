import AppKit
import CaptureCore
import SwiftUI
import UniformTypeIdentifiers

struct ProxySettingsView: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @State private var draft = ProxySettings()
  @State private var page = 0
  @State private var recordingPage = 0
  @State private var selectedMapping: String?
  @State private var selectedLocation: String?
  @State private var mappingEditor: URLMappingRule?
  @State private var localMappingEditor: LocalMappingRule?
  @State private var locationEditor: CaptureLocationRule?
  @State private var editingInclude = true
  @State private var error: String?

  private var locations: [CaptureLocationRule] { recordingPage == 0 ? draft.includes : draft.excludes }
  private var hasUnsavedChanges: Bool { draft != store.proxySettings }
  private var canRetryLoad: Bool {
    if case .failed = store.proxySettingsLoadState { return true }
    return false
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("代理规则").font(.title2.bold())
        Spacer()
        Picker("设置类别", selection: $page) {
          Text("Map Remote").tag(0)
          Text("Recording").tag(1)
          Text("Map Local").tag(2)
          Text("断点").tag(3)
          Text("弱网").tag(4)
          Text("Rewrite").tag(5)
        }.pickerStyle(.segmented).frame(width: 570)
      }.padding(20)
      Divider()
      VStack(alignment: .leading, spacing: 12) {
        if page == 0 { mappingsPage }
        else if page == 1 { recordingSettings }
        else if page == 5 { RewriteSettingsView(rules: $draft.rewrites).id(draft.environmentName) }
        else { DebugSettingsPages(settings: $draft, page: page) }
        VStack(alignment: .leading, spacing: 5) {
          Label(hasUnsavedChanges ? "草稿：有未保存的修改，尚未提交给引擎" : "草稿：与已保存配置一致", systemImage: hasUnsavedChanges ? "pencil.circle.fill" : "checkmark.circle")
            .foregroundStyle(hasUnsavedChanges ? Color.orange : Color.secondary)
          Text("已保存配置的引擎状态：\(store.proxySettingsLoadMessage)")
            .foregroundStyle(.secondary).textSelection(.enabled)
          Text("保存后由引擎确认加载；录制规则匹配原始 URL，未录制的请求仍正常转发。")
            .foregroundStyle(.secondary)
        }.font(.caption)
        if let error {
          Text(InspectorPreview.text(error)).font(.caption).foregroundStyle(.red).textSelection(.enabled)
        }
      }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
      Divider()
      HStack {
        RuleEnvironmentPicker(settings: $draft)
        Button("导入配置…", action: importConfiguration)
        Button("导出配置…", action: exportConfiguration)
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(canRetryLoad && !hasUnsavedChanges ? "重新保存并加载" : "保存") {
          do {
            try draft.validate()
            if store.saveProxySettings(draft) { dismiss() }
            else { error = store.notice ?? "配置保存失败。" }
          } catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
          .disabled(!hasUnsavedChanges && !canRetryLoad)
      }.padding(16)
    }
    .frame(width: 840, height: 550)
    .onAppear {
      draft = store.proxySettings
      page = store.proxySettingsPage
      if let rule = store.pendingMapping {
        page = 0
        mappingEditor = rule
        store.pendingMapping = nil
      }
      if let rule = store.pendingLocalMapping {
        page = 2
        localMappingEditor = rule
        store.pendingLocalMapping = nil
      }
      if let rule = store.pendingExclusion {
        page = 1
        recordingPage = 1
        editingInclude = false
        locationEditor = rule
        store.pendingExclusion = nil
      }
      if let rule = store.pendingInclusion {
        page = 1
        recordingPage = 0
        editingInclude = true
        locationEditor = rule
        store.pendingInclusion = nil
      }
    }
    .onChange(of: draft.environmentName) { _, _ in selectedMapping = nil; selectedLocation = nil }
    .onChange(of: recordingPage) { _, _ in selectedLocation = nil }
    .sheet(item: $mappingEditor) { rule in
      MappingRuleEditor(rule: rule, settings: draft) { updated, moveFirst in
        if let index = draft.mappings.firstIndex(where: { $0.id == updated.id }) {
          draft.mappings[index] = updated
        } else { draft.mappings.append(updated) }
        if moveFirst, let index = draft.mappings.firstIndex(where: { $0.id == updated.id }) {
          draft.mappings.insert(draft.mappings.remove(at: index), at: 0)
        }
        selectedMapping = updated.id
      }
    }
    .sheet(item: $localMappingEditor) { rule in
      LocalMappingEditor(rule: rule) { updated in
        if let index = draft.localMappings.firstIndex(where: { $0.id == updated.id }) {
          draft.localMappings[index] = updated
        } else { draft.localMappings.append(updated) }
      }
    }
    .sheet(item: $locationEditor) { rule in
      RecordingRuleEditor(rule: rule, isInclude: editingInclude) { updated in
        if editingInclude {
          upsert(updated, in: &draft.includes)
        } else {
          upsert(updated, in: &draft.excludes)
        }
        selectedLocation = updated.id
      }
    }
  }

  private var mappingsPage: some View {
    VStack(alignment: .leading, spacing: 12) {
      Toggle("Enable Map Remote · 启用远程映射", isOn: $draft.mappingEnabled)
      Text("按列表顺序使用第一条匹配规则；来源路径末尾 * 的后缀会继承到目标路径。")
        .font(.caption).foregroundStyle(.secondary)
      Table(draft.mappings, selection: $selectedMapping) {
        TableColumn("启用") { rule in
          Toggle("启用规则", isOn: Binding(
            get: { draft.mappings.first(where: { $0.id == rule.id })?.enabled ?? false },
            set: { enabled in
              if let index = draft.mappings.firstIndex(where: { $0.id == rule.id }) {
                draft.mappings[index].enabled = enabled
              }
            })).labelsHidden()
        }.width(40)
        TableColumn("From · 来源") { rule in
          HStack {
            if let earlier = shadowingDescription(for: rule) {
              Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .help(earlier)
            }
            Text(InspectorPreview.text(rule.fromURL)).lineLimit(1)
          }
        }
        TableColumn("To · 目标") { rule in
          Text(InspectorPreview.text(rule.toURL)).lineLimit(1)
        }
      }.alternatingRowBackgrounds(.enabled)
      HStack {
        Button("新增…") { mappingEditor = URLMappingRule(fromURL: "", toURL: "") }
        Button("编辑…") {
          mappingEditor = draft.mappings.first(where: { $0.id == selectedMapping })
        }.disabled(selectedMapping == nil)
        Button("删除") {
          draft.mappings.removeAll { $0.id == selectedMapping }
          selectedMapping = nil
        }.disabled(selectedMapping == nil)
        Spacer()
        Button("移到最前") { moveMappingToFront() }.disabled(!canMoveMapping(-1))
        Button("上移") { moveMapping(-1) }.disabled(!canMoveMapping(-1))
        Button("下移") { moveMapping(1) }.disabled(!canMoveMapping(1))
      }
      if let selected = draft.mappings.first(where: { $0.id == selectedMapping }),
        let warning = shadowingDescription(for: selected) {
        Text(warning).font(.caption).foregroundStyle(.orange)
      }
    }
  }

  private func shadowingDescription(for rule: URLMappingRule) -> String? {
    guard let id = draft.shadowingMappingID(for: rule),
      let index = draft.mappings.firstIndex(where: { $0.id == id }) else { return nil }
    return "此规则被第\(index + 1)条启用规则完全遮蔽，不会被命中。可移到最前并保存。"
  }

  private func moveMappingToFront() {
    guard let index = draft.mappings.firstIndex(where: { $0.id == selectedMapping }), index > 0 else { return }
    draft.mappings.insert(draft.mappings.remove(at: index), at: 0)
  }

  private var recordingSettings: some View {
    VStack(alignment: .leading, spacing: 12) {
      Picker("录制规则", selection: $recordingPage) {
        Text("Include · 包含").tag(0)
        Text("Exclude · 排除").tag(1)
      }.pickerStyle(.segmented).frame(width: 340)
      Text("包含规则为空或全部禁用时录制全部请求；排除规则优先。支持域名、*.example.com 和带协议/端口/路径的 URL。")
        .font(.caption).foregroundStyle(.secondary)
      Table(locations, selection: $selectedLocation) {
        TableColumn("启用") { rule in
          Toggle("启用规则", isOn: Binding(
            get: { locations.first(where: { $0.id == rule.id })?.enabled ?? false },
            set: { enabled in
              if recordingPage == 0 {
                if let index = draft.includes.firstIndex(where: { $0.id == rule.id }) {
                  draft.includes[index].enabled = enabled
                }
              } else if let index = draft.excludes.firstIndex(where: { $0.id == rule.id }) {
                draft.excludes[index].enabled = enabled
              }
            })).labelsHidden()
        }.width(40)
        TableColumn("Location · 匹配位置") { rule in
          Text(InspectorPreview.text(rule.location)).lineLimit(1)
        }
      }.alternatingRowBackgrounds(.enabled)
      HStack {
        Button("新增…") {
          editingInclude = recordingPage == 0
          locationEditor = CaptureLocationRule(location: "")
        }
        Button("编辑…") {
          editingInclude = recordingPage == 0
          locationEditor = locations.first(where: { $0.id == selectedLocation })
        }.disabled(selectedLocation == nil)
        Button("删除") {
          if recordingPage == 0 { draft.includes.removeAll { $0.id == selectedLocation } }
          else { draft.excludes.removeAll { $0.id == selectedLocation } }
          selectedLocation = nil
        }.disabled(selectedLocation == nil)
      }
    }
  }

  private func canMoveMapping(_ offset: Int) -> Bool {
    guard let index = draft.mappings.firstIndex(where: { $0.id == selectedMapping }) else { return false }
    return draft.mappings.indices.contains(index + offset)
  }
  private func moveMapping(_ offset: Int) {
    guard let index = draft.mappings.firstIndex(where: { $0.id == selectedMapping }),
      draft.mappings.indices.contains(index + offset) else { return }
    draft.mappings.swapAt(index, index + offset)
  }
  private func upsert(_ rule: CaptureLocationRule, in rules: inout [CaptureLocationRule]) {
    if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index] = rule }
    else { rules.append(rule) }
  }

  private func importConfiguration() {
    let panel = NSOpenPanel()
    panel.title = "导入代理规则配置"
    panel.allowedContentTypes = [.json]
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      do {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 1024 * 1024 + 1) ?? Data()
        guard data.count <= 1024 * 1024 else { throw SettingsFileError.tooLarge }
        let imported = try JSONDecoder().decode(ProxySettings.self, from: data)
        try imported.validate()
        draft = imported
        selectedMapping = nil
        selectedLocation = nil
        error = nil
      } catch { self.error = "导入失败：\(error.localizedDescription)" }
    }
  }

  private func exportConfiguration() {
    do { try draft.validate() }
    catch { self.error = error.localizedDescription; return }
    let panel = NSSavePanel()
    panel.title = "导出全部环境及代理规则草稿"
    panel.nameFieldStringValue = "star-raft-proxy-settings.json"
    panel.allowedContentTypes = [.json]
    let snapshot = draft
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(snapshot).write(to: url, options: .atomic)
        error = nil
      } catch { self.error = "导出失败：\(error.localizedDescription)" }
    }
  }
}

private enum SettingsFileError: LocalizedError {
  case tooLarge
  var errorDescription: String? { "配置文件超过 1 MiB，请使用较小的规则文件。" }
}

private struct MappingRuleEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State var rule: URLMappingRule
  let settings: ProxySettings
  let onSave: (URLMappingRule, Bool) -> Void
  @State private var error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Map Remote · 映射规则").font(.title3.bold())
      Toggle("启用此规则", isOn: $rule.enabled)
      Form {
        TextField("From · 来源 URL", text: $rule.fromURL, prompt: Text("https://api.example.com/v1/*"))
        TextField("To · 目标 URL", text: $rule.toURL, prompt: Text("http://127.0.0.1:3000/mock/"))
      }.textFieldStyle(.roundedBorder)
      Text("请填写完整 URL（协议、域名、可选端口和路径）。来源路径末尾 * 匹配的后缀会追加到目标路径；精确来源路径只匹配该路径。")
        .font(.caption).foregroundStyle(.secondary)
      Toggle("保留原请求 Host 头", isOn: $rule.preserveHost)
      if let index = shadowingIndex {
        Text("此规则被第\(index + 1)条启用规则完全遮蔽，按当前顺序不会命中。")
          .font(.caption).foregroundStyle(.orange)
        Button("完成并移到最前") { save(moveFirst: true) }
      }
      VStack(alignment: .leading, spacing: 5) {
        Text("规则预览").font(.caption).foregroundStyle(.secondary)
        Text(InspectorPreview.text(rule.fromURL.isEmpty ? "来源 URL" : rule.fromURL)).lineLimit(2)
        Text("↓").foregroundStyle(.secondary)
        Text(InspectorPreview.text(rule.toURL.isEmpty ? "目标 URL" : rule.toURL)).lineLimit(2)
      }.font(.system(size: 11, design: .monospaced))
      if let error { Text(InspectorPreview.text(error)).font(.caption).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("完成") { save(moveFirst: false) }
          .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
      }
    }.padding(22).frame(width: 640)
  }

  private var shadowingIndex: Int? {
    guard let id = settings.shadowingMappingID(for: rule) else { return nil }
    return settings.mappings.firstIndex(where: { $0.id == id })
  }

  private func save(moveFirst: Bool) {
    do {
      try ProxySettings(mappings: [rule]).validate()
      onSave(rule, moveFirst)
      dismiss()
    } catch { self.error = error.localizedDescription }
  }
}

private struct RecordingRuleEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State var rule: CaptureLocationRule
  let isInclude: Bool
  let onSave: (CaptureLocationRule) -> Void
  @State private var error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(isInclude ? "Include · 包含规则" : "Exclude · 排除规则").font(.title3.bold())
      Text(isInclude ? "启用包含规则后，仅录制命中任一已启用包含规则的请求。" : "命中此规则的请求将不再记录，但仍正常转发。")
        .font(.callout).foregroundStyle(.orange)
      Toggle("启用此规则", isOn: $rule.enabled)
      TextField("Location", text: $rule.location, prompt: Text("*.example.com 或 https://example.com:443/api/*"))
        .textFieldStyle(.roundedBorder)
      Text("裸域名匹配该域名；*.example.com 匹配根域及其子域名。需要限定协议、端口或路径时填写完整 URL，端口 * 表示任意端口，路径可使用末尾 *。排除规则始终优先。")
        .font(.caption).foregroundStyle(.secondary)
      Text("录制规则匹配映射前的原始 URL。若当前目录合并了多个来源，请核对匹配位置。")
        .font(.caption).foregroundStyle(.secondary)
      if let error { Text(InspectorPreview.text(error)).font(.caption).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("完成") {
          do {
            var settings = ProxySettings()
            settings.includes = [rule]
            try settings.validate()
            onSave(rule)
            dismiss()
          } catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
      }
    }.padding(22).frame(width: 600)
  }
}
