import AppKit
import CaptureCore
import SwiftUI

@main
struct StarRaftApp: App {
  @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var appDelegate
  @StateObject private var store = AppStore.shared

  var body: some Scene {
    WindowGroup("星舟") {
      ContentView()
        .environmentObject(store)
        .frame(minWidth: 980, minHeight: 620)
    }
    .defaultSize(width: 1200, height: 780)
    .commands {
      CommandGroup(replacing: .newItem) {
        Button("新建请求…") { store.requestToEdit = RequestDraft(method: "GET", url: "") }.keyboardShortcut("n")
        Button("编辑并重发…") { if let flow = store.selectedFlow { store.prepareReplay(flow) } }
          .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(store.selectedFlow == nil)
        Button("复制 cURL") { if let flow = store.selectedFlow { store.copy(FlowActions.curlCommand(for: flow)) } }
          .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(store.selectedFlow == nil)
      }
      CommandGroup(after: .appInfo) {
        CrashConsent(reporter: store.crashes)
        Button("检查更新…") { UpdateController.shared.check() }
      }
      CommandMenu("抓包") {
        Button(store.state == .running ? "停止抓包" : "开始抓包") { store.toggleCapture() }
          .keyboardShortcut("r", modifiers: [.command])
          .disabled(store.localCaptureBusy || store.state == .starting || store.state == .stopping || (store.isSessionBusy && store.state != .running))
        Button("连接与证书…") { store.showConnection = true }
          .keyboardShortcut("m", modifiers: [.command, .shift])
        Button("代理规则…") { store.showProxySettings = true }
          .keyboardShortcut(",", modifiers: [.command])
        Divider()
        Button("加密保存会话…") { store.saveSession(encrypt: true) }
        Button("仅保存收藏…") { store.saveSession(favoritesOnly: true) }
        Button("保存不含正文和消息的副本…") { store.saveSession(omitBodies: true) }
        Button("保存会话…") { store.saveSession() }
          .keyboardShortcut("s", modifiers: [.command])
          .disabled(store.flows.isEmpty || store.isSessionBusy)
        Button("打开会话…") { store.openSession() }
          .keyboardShortcut("o", modifiers: [.command])
          .disabled(store.state == .running || store.state == .starting || store.state == .stopping || store.isSessionBusy)
        Menu("最近打开的会话") {
          ForEach(store.recentSessionURLs, id: \.self) { url in
            Button(url.lastPathComponent) { store.openSession(at: url) }.help(url.path)
          }
          Divider()
          Button("清除最近记录") { store.clearRecentSessions() }
        }.disabled(store.recentSessionURLs.isEmpty)
        SessionRecoveryMenu(store: store)
        Button("性能与存储…") { store.showLimits = true }
        Button("切换收藏") { store.toggleFavorite() }.keyboardShortcut("d").disabled(store.selectedFlow == nil)
        Button("清空未收藏请求") { store.keepFavorites() }.disabled(!store.flows.contains { $0.annotation?.isFavorite == true })
        Button("清空请求") { store.clear() }.keyboardShortcut("k", modifiers: [.command])
        Button("导出脱敏 HAR…") { store.exportHAR(redactSensitive: true) }
          .keyboardShortcut("e", modifiers: [.command])
          .disabled(store.filteredFlows.isEmpty || store.isExporting)
        Button("导出完整 HAR…") { store.exportHAR(redactSensitive: false) }
          .disabled(store.filteredFlows.isEmpty || store.isExporting)
      }
    }
    WindowGroup("请求详情", id: "request", for: String.self) { $id in
      RequestWindow(id: id).environmentObject(store).frame(minWidth: 720, minHeight: 580)
    }.defaultSize(width: 960, height: 720)
  }
}

private struct RequestWindow: View {
  let id: String?
  @EnvironmentObject var store: AppStore
  @State private var tab = 0
  var body: some View {
    if let flow = store.flows.first(where: { $0.id == id }) {
      FlowDetail(flow: flow, tab: $tab, detached: true).navigationTitle(flow.host + " · " + String(flow.path.prefix(60)))
    } else { ContentUnavailableView("请求已移除", systemImage: "tray") }
  }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
  private let telemetry = StartupReport(directory: URL.applicationSupportDirectory.appendingPathComponent("StarRaft"))
  private var reporting: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    AppStore.shared.crashes.launch()
    AppStore.shared.startCaptureOnLaunch()
    UpdateController.shared.schedule()
    let version = UpdateController.installedVersion
    reporting = Task { [telemetry] in await telemetry.launch(version: version) }
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    // Initial document events precede didFinishLaunching. Record the intent even
    // if decoding fails so opening a snapshot never unexpectedly starts capture.
    guard let url = urls.first else { return }
    AppStore.shared.openSession(at: url)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    Task { @MainActor in
      let store = AppStore.shared
      if await store.prepareToQuit() {
        self.reporting?.cancel()
        UpdateController.shared.cancel()
        store.shutdown()
        sender.reply(toApplicationShouldTerminate: true)
      } else { sender.reply(toApplicationShouldTerminate: false) }
    }
    return .terminateLater
  }
}

private struct CrashConsent: View {
  @ObservedObject var reporter: CrashReporter
  var body: some View {
    Toggle("发送崩溃与异常报告", isOn: Binding(get: { reporter.enabled }, set: { enabled in
      if enabled {
        let panel = NSAlert()
        panel.messageText = "允许星舟发送崩溃与异常报告？"
        panel.informativeText = "将向 www.feiwenchao.com 发送随机安装标识、版本、系统、异常时间、类型、退出码及程序内堆栈偏移，不含抓包内容。报告最多暂存 7 天，关闭后清除待发报告。"
        panel.addButton(withTitle: "允许")
        panel.addButton(withTitle: "取消")
        guard panel.runModal() == .alertFirstButtonReturn else { return }
      }
      do { try reporter.setEnabled(enabled) } catch { NSAlert(error: error).runModal() }
    }))
  }
}
