import CaptureCore
import SwiftUI

struct RuleStatusMenu: View {
  @EnvironmentObject private var store: AppStore
  private var settings: ProxySettings { store.proxySettings }
  private var color: Color {
    switch store.proxySettingsLoadState {
    case .loaded: return .green
    case .pending: return .orange
    case .failed: return .red
    case .stopped: return .secondary
    }
  }
  var body: some View {
    Menu {
      Label(store.proxySettingsLoadState.title, systemImage: store.proxySettingsLoadState.symbol)
      Text(store.proxySettingsLoadMessage)
      Divider()
      Menu("环境 · \(settings.environmentName)") {
        ForEach(settings.environmentNames, id: \.self) { name in
          Button {
            var changed = settings
            changed.selectEnvironment(name)
            store.saveProxySettings(changed)
          } label: {
            if name == settings.environmentName { Label(name, systemImage: "checkmark") }
            else { Text(name) }
          }.disabled(name == settings.environmentName)
        }
        Divider()
        Button("管理环境…") { open(0) }
      }
      Text("已保存配置")
      Button("Map Remote · \(settings.mappingEnabled ? settings.mappings.filter(\.enabled).count : 0) 条启用") { open(0) }
      Button("Map Local · \(settings.localMappings.filter(\.enabled).count) 条启用") { open(2) }
      Button("Recording · 包含 \(settings.includes.filter(\.enabled).count) / 排除 \(settings.excludes.filter(\.enabled).count)") { open(1) }
      Button("断点 · \(settings.breakpoints.filter(\.enabled).count) 条启用") { open(3) }
      Button("Rewrite · \(settings.rewrites.filter(\.enabled).count) 条启用") { open(5) }
      Button(settings.throttle.enabled ? "弱网 · 已启用" : "弱网 · 关闭") { open(4) }
    } label: {
      Label("规则 · \(store.proxySettingsLoadState.title)", systemImage: store.proxySettingsLoadState.symbol)
    }.fixedSize()
      .foregroundStyle(color)
      .help("代理规则：\(store.proxySettingsLoadState.title)\n\(store.proxySettingsLoadMessage)")
      .accessibilityLabel("代理规则，\(store.proxySettingsLoadState.title)")
  }
  private func open(_ page: Int) { store.proxySettingsPage = page; store.showProxySettings = true }
}
