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
        Button("复制 cURL") { if let flow = store.selectedFlow { store.copyRequest(flow, option: .curl) } }
          .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(store.selectedFlow == nil)
      }
      CommandGroup(after: .appInfo) {
        Button("隐私与诊断…") { store.showPrivacy = true }
        Button("检查更新…") { UpdateController.shared.check() }
      }
      CommandGroup(after: .help) {
        Button("意见反馈…") { store.showFeedback = true }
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
  private var launchTask: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    launchTask = Task {
      let ready = await UpdateRelaunch.waitForPreviousInstance()
      guard !Task.isCancelled else { return }
      guard ready else { UpdateRelaunch.requestQuit(); return }
      AppStore.shared.startReporting()
      AppStore.shared.startCaptureOnLaunch()
      UpdateController.shared.schedule()
    }
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    // Initial document events precede didFinishLaunching. Record the intent even
    // if decoding fails so opening a snapshot never unexpectedly starts capture.
    guard let url = urls.first else { return }
    AppStore.shared.openSession(at: url)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    let updater = UpdateController.shared
    updater.beginQuit()
    Task { @MainActor in
      let store = AppStore.shared
      let ready = await store.prepareToQuit {
        await updater.installPending { application in try await UpdateRelaunch.open(application) }
      }
      if ready {
        self.launchTask?.cancel()
        updater.cancel()
        store.shutdown()
      } else {
        updater.quitCancelled(proxyError: store.localProxyRestoreNeeded ? store.notice : nil)
      }
      sender.reply(toApplicationShouldTerminate: ready)
    }
    return .terminateLater
  }
}

struct PrivacyPanel: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var reporter: CrashReporter
  @State private var failed = false

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label("隐私与诊断", systemImage: "hand.raised").font(.title2.bold())
      Text("两项均可单独选择。随时取消勾选即可停止发送并清除对应的待发记录。")
      GroupBox {
        VStack(alignment: .leading, spacing: 7) {
          Toggle("发送使用统计", isOn: Binding(get: { store.startupReporting }, set: { value in
            do { try store.setStartupReporting(value) } catch { failed = true }
          }))
          Text("从下次启动起，每次发送一次启动事件，用于统计安装数和活跃情况。事件明细保留 30 天，安装和每日活跃记录长期保留。")
            .foregroundStyle(.secondary)
          Divider().padding(.vertical, 3)
          Toggle("自动发送崩溃与异常报告", isOn: Binding(get: { reporter.enabled }, set: { value in
            do { try reporter.setEnabled(value) } catch { failed = true }
          }))
          Text("用于定位故障。报告包括时间、异常类型、预设描述和模块，可能包含信号、退出码和程序栈偏移。本地最多保留 7 天，服务端明细保留 30 天，问题汇总长期保留。")
            .foregroundStyle(.secondary)
        }.padding(8)
      }
      Text("两项共用星舟的随机安装 ID，另附事件 ID、应用标识、版本和系统类别。不会发送抓包内容、原始日志、账号或文件路径。").font(.callout)
      if failed { Text("无法更新设置，请检查本机数据目录权限。").foregroundStyle(.red) }
      HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction) }
    }.padding(22).frame(width: 490).fixedSize(horizontal: false, vertical: true)
  }
}
