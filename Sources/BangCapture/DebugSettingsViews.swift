import AppKit
import CaptureCore
import SwiftUI

struct DebugSettingsPages: View {
  @Binding var settings: ProxySettings
  let page: Int
  @State private var selectedLocal: String?
  @State private var selectedBreakpoint: String?
  @State private var localEditor: LocalMappingRule?
  @State private var breakpointEditor: BreakpointRule?

  var body: some View {
    Group {
      if page == 2 { localMappings }
      else if page == 3 { breakpoints }
      else { throttle }
    }
    .sheet(item: $localEditor) { rule in
      LocalMappingEditor(rule: rule) { updated in
        if let index = settings.localMappings.firstIndex(where: { $0.id == updated.id }) {
          settings.localMappings[index] = updated
        } else { settings.localMappings.append(updated) }
        selectedLocal = updated.id
      }
    }
    .sheet(item: $breakpointEditor) { rule in
      BreakpointRuleEditor(rule: rule) { updated in
        if let index = settings.breakpoints.firstIndex(where: { $0.id == updated.id }) {
          settings.breakpoints[index] = updated
        } else { settings.breakpoints.append(updated) }
        selectedBreakpoint = updated.id
      }
    }
  }

  private var localMappings: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Map Local · 使用本机文件作为响应").font(.headline)
      Text("按顺序匹配第一条启用规则，优先于 Map Remote。单文件最大 16 MiB；文件不可读时返回明确错误响应。")
        .font(.caption).foregroundStyle(.secondary)
      Table(settings.localMappings, selection: $selectedLocal) {
        TableColumn("启用") { rule in
          Toggle("启用本地映射", isOn: Binding(get: {
            settings.localMappings.first(where: { $0.id == rule.id })?.enabled ?? false
          }, set: { value in
            if let index = settings.localMappings.firstIndex(where: { $0.id == rule.id }) { settings.localMappings[index].enabled = value }
          })).labelsHidden()
        }.width(40)
        TableColumn("From · 来源") { Text(InspectorPreview.text($0.fromURL)).lineLimit(1) }
        TableColumn("File · 本机文件") { Text(InspectorPreview.text($0.filePath)).lineLimit(1) }
        TableColumn("状态") { Text(String($0.statusCode)) }.width(50)
      }.alternatingRowBackgrounds(.enabled)
      HStack {
        Button("新增…") { localEditor = LocalMappingRule() }
        Button("编辑…") { localEditor = settings.localMappings.first { $0.id == selectedLocal } }.disabled(selectedLocal == nil)
        Button("删除") { settings.localMappings.removeAll { $0.id == selectedLocal }; selectedLocal = nil }.disabled(selectedLocal == nil)
        Spacer()
        Button("上移") { moveLocal(-1) }.disabled(!canMoveLocal(-1))
        Button("下移") { moveLocal(1) }.disabled(!canMoveLocal(1))
      }
    }
  }

  private var breakpoints: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Breakpoints · 请求与响应断点").font(.headline)
      Text("匹配原始 URL；在请求发送前或响应返回前暂停。可在挂起面板编辑并继续或终止；超过 1 MiB 的正文自动放行，最多等待 120 秒。")
        .font(.caption).foregroundStyle(.secondary)
      Table(settings.breakpoints, selection: $selectedBreakpoint) {
        TableColumn("启用") { rule in
          Toggle("启用断点", isOn: Binding(get: {
            settings.breakpoints.first(where: { $0.id == rule.id })?.enabled ?? false
          }, set: { value in
            if let index = settings.breakpoints.firstIndex(where: { $0.id == rule.id }) { settings.breakpoints[index].enabled = value }
          })).labelsHidden()
        }.width(40)
        TableColumn("Location · 匹配位置") { Text(InspectorPreview.text($0.location)).lineLimit(1) }
        TableColumn("阶段") { rule in Text([rule.onRequest ? "请求" : "", rule.onResponse ? "响应" : ""].filter { !$0.isEmpty }.joined(separator: "、")) }.width(100)
      }.alternatingRowBackgrounds(.enabled)
      HStack {
        Button("新增…") { breakpointEditor = BreakpointRule() }
        Button("编辑…") { breakpointEditor = settings.breakpoints.first { $0.id == selectedBreakpoint } }.disabled(selectedBreakpoint == nil)
        Button("删除") { settings.breakpoints.removeAll { $0.id == selectedBreakpoint }; selectedBreakpoint = nil }.disabled(selectedBreakpoint == nil)
      }
    }
  }

  private var throttle: some View {
    VStack(alignment: .leading, spacing: 18) {
      Toggle("Throttle · 启用弱网模拟", isOn: $settings.throttle.enabled)
      Text("延迟作用于新请求；带宽按每条连接分别限制，包含 TLS 开销和 WebSocket 数据，保存后也会作用于已有连接。0 KB/s 表示不限速。Map Local 合成响应不受下载带宽限制。")
        .font(.caption).foregroundStyle(.secondary)
      HStack {
        Text("预设")
        Button("3G") { preset(latency: 300, upload: 64, download: 192) }
        Button("4G") { preset(latency: 80, upload: 512, download: 2048) }
        Button("高延迟") { preset(latency: 1500, upload: 0, download: 0) }
        Button("恢复不限速") { settings.throttle = ThrottleSettings() }
      }
      Form {
        TextField("延迟（ms）", value: $settings.throttle.latencyMilliseconds, format: .number.grouping(.never))
        TextField("上传（KB/s）", value: bandwidth(\.uploadBytesPerSecond), format: .number.grouping(.never))
        TextField("下载（KB/s）", value: bandwidth(\.downloadBytesPerSecond), format: .number.grouping(.never))
      }.textFieldStyle(.roundedBorder).frame(maxWidth: 460)
      Text("可直接修改为自定义数值。1 KB = 1024 字节；延迟上限 60000 ms，带宽上限 1048576 KB/s。")
        .font(.caption).foregroundStyle(.secondary)
      Spacer()
    }
  }

  private func bandwidth(_ key: WritableKeyPath<ThrottleSettings, Int>) -> Binding<Double> {
    Binding(get: { Double(settings.throttle[keyPath: key]) / 1024 }, set: { value in
      guard value.isFinite, value >= -1_048_576, value <= 1_048_576 else { return }
      settings.throttle[keyPath: key] = Int((value * 1024).rounded())
    })
  }

  private func preset(latency: Int, upload: Int, download: Int) {
    settings.throttle = ThrottleSettings(enabled: true, latencyMilliseconds: latency, uploadBytesPerSecond: upload * 1024, downloadBytesPerSecond: download * 1024)
  }
  private func canMoveLocal(_ offset: Int) -> Bool {
    guard let index = settings.localMappings.firstIndex(where: { $0.id == selectedLocal }) else { return false }
    return settings.localMappings.indices.contains(index + offset)
  }
  private func moveLocal(_ offset: Int) {
    guard let index = settings.localMappings.firstIndex(where: { $0.id == selectedLocal }), canMoveLocal(offset) else { return }
    settings.localMappings.swapAt(index, index + offset)
  }
}

private struct LocalMappingEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State var rule: LocalMappingRule
  let onSave: (LocalMappingRule) -> Void
  @State private var error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Map Local · 本地映射").font(.title3.bold())
      Toggle("启用此规则", isOn: $rule.enabled)
      Form {
        TextField("From · 来源 URL", text: $rule.fromURL, prompt: Text("https://api.example.com/v1/*"))
        HStack {
          TextField("File · 本机文件", text: $rule.filePath)
          Button("选择…", action: chooseFile)
        }
        TextField("响应状态码", value: $rule.statusCode, format: .number.grouping(.never))
        TextField("Content-Type", text: $rule.contentType, prompt: Text("留空根据文件类型推断"))
      }.textFieldStyle(.roundedBorder)
      Text("来源规则与 Map Remote 相同。路径末尾 * 匹配多个 URL，但始终响应同一个文件；不映射目录。单文件最大 16 MiB。")
        .font(.caption).foregroundStyle(.secondary)
      if let error { Text(InspectorPreview.text(error)).font(.caption).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("完成") {
          do { try ProxySettings(localMappings: [rule]).validate(); onSave(rule); dismiss() }
          catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
      }
    }.padding(22).frame(width: 640)
  }

  private func chooseFile() {
    let panel = NSOpenPanel()
    panel.title = "选择本地响应文件"
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.begin { response in
      if response == .OK, let url = panel.url { rule.filePath = url.path }
    }
  }
}

private struct BreakpointRuleEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State var rule: BreakpointRule
  let onSave: (BreakpointRule) -> Void
  @State private var error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Breakpoint · 断点规则").font(.title3.bold())
      Toggle("启用此规则", isOn: $rule.enabled)
      TextField("Location", text: $rule.location, prompt: Text("*.example.com 或 https://example.com:443/api/*"))
        .textFieldStyle(.roundedBorder)
      HStack {
        Toggle("请求发送前", isOn: $rule.onRequest)
        Toggle("响应返回前", isOn: $rule.onResponse)
      }
      Text("位置语法与 Recording 相同，匹配映射前的原始 URL。至少选择一个阶段；暂停期间客户端会等待，可能超时。")
        .font(.caption).foregroundStyle(.secondary)
      if let error { Text(InspectorPreview.text(error)).font(.caption).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("完成") {
          do { try ProxySettings(breakpoints: [rule]).validate(); onSave(rule); dismiss() }
          catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
      }
    }.padding(22).frame(width: 600)
  }
}
