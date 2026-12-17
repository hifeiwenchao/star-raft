import CaptureCore
import SwiftUI

struct ContentView: View {
  @EnvironmentObject var store: AppStore
  private struct RuleSelection: Identifiable {
    let id = UUID()
    let url: String?
    let sample: CaptureFlow?
  }
  @State private var ruleSelection: RuleSelection?
  @State private var annotationTarget: CaptureFlow?
  @State private var analysis: AnalysisSnapshot?
  private struct AnalysisSnapshot: Identifiable { let id = UUID(); let flows: [CaptureFlow]; let selectedID: String? }
  @State private var showRecording = false
  @State private var detailTab = 0
  @State private var showRequestListHelp = false
  private var active: Bool { store.state == .running || store.state == .starting }
  var body: some View {
    VStack(spacing: 0) {
    NavigationSplitView {
      VStack(spacing: 0) {
        RequestFiltersView()
        if store.annotations.values.contains(where: { $0.isPinned == true }) {
          ScrollView(.horizontal) {
            HStack {
              ForEach(store.filteredFlows.filter { $0.annotation?.isPinned == true }) { flow in
                Button { store.selectedID = flow.id } label: {
                  Label(String(flow.path.prefix(28)), systemImage: "pin.fill").lineLimit(1)
                }.help(flow.effectiveURL)
              }
            }.padding(4)
          }.frame(height: 34)
        }
        Divider()
        Group {
        if store.flows.isEmpty {
          EmptyList(store: store)
        } else if store.filteredFlows.isEmpty {
          ContentUnavailableView(
            label: { Label("没有匹配的请求", systemImage: "magnifyingglass") },
            description: { Text("当前筛选条件下没有请求，已有记录仍保留。") },
            actions: { Button("清除筛选") {
              store.search = ""; store.methodFilter = ""; store.statusFilter = ""; store.hostFilter = ""; store.protocolFilter = ""; store.annotationFilter = .all
            } })
        } else {
          URLTreeTable(tree: store.visibleTree, sessionTree: store.sessionTree, selectedID: $store.selectedID,
            followLatest: $store.followLatest,
            requestStates: store.requestStates, annotations: store.annotations,
            latestFlowID: store.filteredFlows.last?.id, onMap: store.prepareMapping, onExclude: store.prepareExclusion,
            onMapDirectory: store.prepareDirectoryMapping, onRecording: { store.prepareRecording($0, include: $1) },
            onMapLocal: store.prepareLocalMapping, onThrottle: store.prepareThrottle, onMock: store.createMock, onDecrypt: openDecryption,
            canReplay: { id in
              guard let flow = request(id) else { return false }
              return store.state == .running && !store.isReplayingRequest && flow.webSocket == nil
            },
            onEditReplay: { id in if let flow = request(id) { store.prepareReplay(flow) } },
            onRepeat: { id in if let flow = request(id) { store.repeatRequest(flow) } },
            hasMappedURL: { id in
              guard let flow = request(id) else { return false }
              return flow.effectiveURL != flow.url
            },
            onCopy: { id, option in
              if let flow = request(id) { store.copy(option.text(for: flow)) }
            },
            onAnnotate: { annotationTarget = request($0) })
        }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        Divider()
        HStack(spacing: 6) {
          Text(hasRequestFilters ? "\(store.filteredFlows.count) / \(store.flows.count) 条" : "\(store.flows.count) 条请求")
            .foregroundStyle(hasRequestFilters ? Color.accentColor : .secondary)
            .help("匹配 \(store.filteredFlows.count) 条 / 共保留 \(store.flows.count) 条请求")
          if store.hasUnsavedSessionChanges {
            Circle().fill(Color.secondary).frame(width: 5, height: 5)
              .accessibilityLabel("会话有未保存的更改")
          }
          Spacer(minLength: 0)
          Toggle("自动滚到最新", isOn: $store.followLatest).toggleStyle(.checkbox)
            .help("滚动到实际最新的请求；手动向上滚动后暂停跟随")
          Button { showRequestListHelp.toggle() } label: {
            Image(systemName: "info.circle").frame(width: 22, height: 22).contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityLabel("请求列表说明")
            .help("查看自动滚动和记录保留说明")
            .popover(isPresented: $showRequestListHelp, arrowEdge: .bottom) {
              VStack(alignment: .leading, spacing: 10) {
                Text("请求列表说明").font(.headline)
                Text("当前会话").font(.callout.weight(.semibold))
                Text(store.sessionFileURL?.lastPathComponent ?? "未命名会话")
                  .textSelection(.enabled)
                Text(store.hasUnsavedSessionChanges ? "有未保存的更改（⌘S 保存）" : "没有未保存的更改")
                  .foregroundStyle(.secondary)
                if let url = store.sessionFileURL {
                  Text(url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Divider()
                Text("自动滚到最新").font(.callout.weight(.semibold))
                Text("开启后，滚动到实际最新请求所在位置；若目录已折叠则定位到该目录。手动向上滚动会暂停，可再次勾选开启。")
                Divider()
                Text("记录保留").font(.callout.weight(.semibold))
                Text("优先保留活跃长连接和收藏请求。点击底部状态栏设置容量，达到预算时释放较早正文；被释放的正文无法恢复。")
                HStack { Spacer(); Button("知道了") { showRequestListHelp = false } }
              }.font(.callout).padding(16).frame(width: 300)
            }
        }.font(.caption).foregroundStyle(.secondary)
          .padding(.horizontal, 10).padding(.vertical, 4)
          .help((store.sessionFileURL?.path ?? "未命名会话") + (store.hasUnsavedSessionChanges ? " · 未保存（⌘S 保存）" : " · 无未保存的更改"))
      }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationSplitViewColumnWidth(min: 280, ideal: 350, max: 500)
    } detail: {
      if let flow = store.selectedFlow {
        FlowDetail(flow: flow, tab: $detailTab)
      } else {
        Welcome(store: store)
      }
    }
    .navigationTitle("")
    .sheet(isPresented: $showRecording) { RecordingPanel(recording: store.recording) }
    .toolbar {
      ToolbarItem(placement: .navigation) {
        Button { store.paused.toggle() } label: {
          Label(store.paused ? "恢复录制" : "暂停录制", systemImage: store.paused ? "play.circle.fill" : "pause.circle")
        }.help(store.paused ? "录制已暂停，点击恢复" : "暂停记录请求和消息，代理继续转发")
        .tint(store.paused ? .orange : nil)
      }
      ToolbarItem(placement: .navigation) {
        HStack(spacing: 6) {
          Circle().fill(stateColor).frame(width: 7, height: 7)
          Text(stateLabel).font(.callout).foregroundStyle(.secondary)
          RecordingStatus(recording: store.recording) { showRecording = true }
      }
      }
      ToolbarItem(placement: .navigation) {
        Button { store.clear() } label: {
          Image(systemName: "trash").frame(width: 24, height: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(store.flows.isEmpty || store.isSessionBusy)
          .help("清空请求（⌘K）").accessibilityLabel("清空请求")
      }
      ToolbarItem(placement: .navigation) {
        Button {
          store.toggleCapture()
        } label: {
          HStack(spacing: 5) {
            Image(systemName: active ? "stop.fill" : "play.fill")
            Text(active ? "停止抓包" : "开始抓包")
          }
        }.buttonStyle(.borderedProminent).tint(active ? .red : .accentColor).disabled(
          store.localCaptureBusy || store.state == .stopping || store.state == .starting || (store.isSessionBusy && !active))
      }
      ToolbarItem(placement: .navigation) {
        Button {
          store.showConnection = true
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "network")
            Text("连接与证书")
          }.padding(.horizontal, 3).frame(height: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).help("本机与手机连接、证书安装及自检")
      }
      ToolbarItemGroup(placement: .primaryAction) {
        RuleStatusMenu()
        if store.proxySettings.throttle.enabled {
          Button("弱网模拟") { store.proxySettingsPage = 4; store.showProxySettings = true }
            .foregroundStyle(.orange).help("弱网模拟已启用，点击调整带宽和延迟")
        }
        if !store.pendingBreakpoints.isEmpty {
          Button("断点 \(store.pendingBreakpoints.count)") { store.showBreakpoints = true }
            .foregroundStyle(.orange).help("查看挂起的请求或响应")
        }
        HStack(spacing: 5) {
          Image(systemName: "desktopcomputer").foregroundStyle(.secondary).accessibilityHidden(true)
          Text("本机请求").fixedSize().accessibilityHidden(true)
          Toggle("抓取本机请求", isOn: Binding(
            get: { store.localCaptureEnabled }, set: { store.setLocalCapture($0) }
          )).labelsHidden().toggleStyle(.switch).controlSize(.small)
            .accessibilityLabel("抓取本机请求")
            .disabled(store.localCaptureBusy || store.isSessionBusy)
        }
        .help("抓取这台 Mac 上浏览器和 App 的 HTTP/HTTPS 请求；HTTPS 需先在连接面板安装并信任证书。关闭、停止或退出后恢复原代理配置。")
        if store.localCaptureBusy { ProgressView().controlSize(.small).help("正在处理本机代理配置…") }
        if store.localProxyRestoreNeeded {
          Button("重试恢复") { store.retryLocalProxyRestore() }.disabled(store.localCaptureBusy)
        }
        Menu {
          Toggle("合并同方法、同 URL 请求", isOn: $store.collapseDuplicates)
          Button("长连接录制与历史…") { showRecording = true }
          Divider()
          Button("请求分析…") { analysis = AnalysisSnapshot(flows: store.flows, selectedID: store.selectedID) }
            .disabled(store.flows.isEmpty)
          Button("响应解密规则…") { ruleSelection = RuleSelection(url: nil, sample: store.selectedFlow) }
          Button("代理规则…") { store.showProxySettings = true }
          Divider()
          Button("导出脱敏 HAR…") { store.exportHAR(redactSensitive: true) }
            .disabled(store.filteredFlows.isEmpty || store.isExporting)
          Button("导出完整 HAR…") { store.exportHAR(redactSensitive: false) }
            .disabled(store.filteredFlows.isEmpty || store.isExporting)
        } label: {
          Label("更多操作", systemImage: "ellipsis.circle")
        }.labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
          .help("更多操作：代理规则与 HAR 导出").accessibilityLabel("更多操作")

        }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
      Divider()
      TimelineView(.periodic(from: .now, by: 1)) { _ in
        Button(":\(store.port) · " + store.usage + " · MQTT \(store.packetRate) 包/s") { store.showLimits = true }
          .font(.caption.monospacedDigit()).buttonStyle(.plain).foregroundStyle(.secondary)
          .padding(.horizontal, 10).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
      }
      if bannerMessage != nil {
        Divider()
        statusBanner.fixedSize(horizontal: false, vertical: true)
      }
    }.sheet(
      isPresented: $store.showConnection
    ) { ConnectionView() }.sheet(isPresented: $store.showLimits) { RetentionPanel(limits: store.configuredLimits) }.sheet(isPresented: $store.showProxySettings) {
      ProxySettingsView()
    }.sheet(isPresented: Binding(get: { store.requestToEdit != nil }, set: { if !$0 { store.requestToEdit = nil } })) {
      if let draft = store.requestToEdit { RequestEditorView(draft: draft) { store.replayRequest($0) } }
    }.sheet(item: $annotationTarget) { flow in
      CaptureAnnotationEditor(flow: flow)
    }.sheet(item: $ruleSelection) { selection in
      DecryptionRulesView(store: store.decryptionRules, initialURL: selection.url, sample: selection.sample)
    }.sheet(item: $analysis) { snapshot in
      CaptureAnalysisView(flows: snapshot.flows, selectedID: snapshot.selectedID) { id in
        analysis = nil
        guard store.flows.contains(where: { $0.id == id }) else { store.notice = "此请求已移出当前会话"; return }
        if !store.filteredFlows.contains(where: { $0.id == id }) {
          store.search = ""; store.methodFilter = ""; store.statusFilter = ""; store.hostFilter = ""
          store.protocolFilter = ""; store.annotationFilter = .all
        }
        store.followLatest = false
        store.selectedID = id
        detailTab = 1
      }
    }.sheet(isPresented: $store.showBreakpoints) {
      BreakpointView()
    }.frame(minWidth: 900, minHeight: 600)
  }
  private func request(_ id: String) -> CaptureFlow? {
    store.flows.first { $0.id == id }
  }

  private func openDecryption(_ source: String) {
    if let flow = store.flows.first(where: { $0.id == source }) {
      var url = URLComponents(string: flow.url)
      url?.percentEncodedQuery = nil
      url?.fragment = nil
      ruleSelection = RuleSelection(url: url?.string, sample: flow)
    } else {
      let prefix = String(source.dropLast())
      let sample = store.flows.last { $0.effectiveURL.hasPrefix(prefix) && $0.responseBody != nil }
      ruleSelection = RuleSelection(url: store.originalDirectorySource(source), sample: sample)
    }
  }

  private var hasRequestFilters: Bool {
    store.annotationFilter != .all || !store.search.isEmpty || !store.hostFilter.isEmpty || !store.protocolFilter.isEmpty
      || !store.methodFilter.isEmpty || !store.statusFilter.isEmpty
  }
  @ViewBuilder private var statusBanner: some View {
    if let message = bannerMessage {
      HStack(alignment: .top, spacing: 9) {
        Image(systemName: bannerPresentation.symbolName).foregroundStyle(bannerColor)
        Text(message).font(.callout).textSelection(.enabled)
        Spacer()
        if bannerIsNotice {
          Button {
            store.notice = nil
          } label: {
            Image(systemName: "xmark")
          }.buttonStyle(.plain).help("关闭提示")
        }
      }.padding(12).background(.bar)
    }
  }
  private var bannerMessage: String? {
    if let warning = store.captureLossMessage { return warning }
    if let warning = store.localProxyHealth, store.localCaptureEnabled {
      return "本机抓包未完全生效：\(warning) 请检查网络设置，或关闭后重新开启「本机请求」。"
    }
    if case .failed(let message) = store.state { return message }
    return store.notice
  }
  private var bannerPresentation: NoticePresentation {
    if bannerIsNotice, let presentation = store.noticePresentation { return presentation }
    return NoticePresentation.presentation(for: "需要处理")
  }
  private var bannerIsNotice: Bool {
    guard store.captureLossMessage == nil,
      !(store.localCaptureEnabled && store.localProxyHealth != nil) else { return false }
    if case .failed = store.state { return false }
    return store.notice != nil
  }
  private var bannerColor: Color {
    switch bannerPresentation.severity {
    case .success: return .green
    case .information: return .secondary
    case .warning: return .orange
    }
  }
  private var stateLabel: String {
    switch store.state {
    case .stopped: return "已停止"
    case .starting: return "正在启动…"
    case .running: return store.paused ? "录制已暂停" : "正在抓包 · :\(store.port)"
    case .stopping: return "正在停止…"
    case .failed: return "启动失败"
    }
  }
  private var stateColor: Color {
    switch store.state {
    case .running: return store.paused ? .orange : .green
    case .failed: return .red
    case .starting, .stopping: return .orange
    default: return .secondary
    }
  }
}
struct EmptyList: View {
  @ObservedObject var store: AppStore
  private var active: Bool { store.state == .running || store.state == .starting }
  var body: some View {
    VStack(spacing: 8) {
      Image(systemName: "tray").font(.largeTitle).foregroundStyle(.secondary)
      Text(active ? "等待请求" : "尚未开始抓包").font(.headline)
      Text(active ? "在本机或手机发起请求，即可在这里查看。" : "先启动代理，再连接需要调试的设备。")
        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
      Button(active ? "检查连接" : "开始抓包") {
        if active { store.showConnection = true } else { store.start() }
      }.disabled(store.localCaptureBusy || store.isSessionBusy)
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}
struct Welcome: View {
  @ObservedObject var store: AppStore
  var body: some View {
    VStack(spacing: 16) {
      Image(systemName: "network").font(.system(size: 44, weight: .light)).foregroundStyle(.tint)
      Text(store.flows.isEmpty ? "让接口请求清晰可见" : "选择一条请求查看详情").font(.title2.bold())
      Text("支持抓取本机与手机的 HTTP / HTTPS 请求。").foregroundStyle(.secondary).multilineTextAlignment(
        .center)
      VStack(alignment: .leading, spacing: 14) {
        Step(n: "1", t: "开始抓包", d: "点击顶部「开始抓包」，启动本地代理。")
        Step(n: "2", t: "选择抓包设备", d: "开启「本机请求」，或为同一局域网的手机设置代理。")
        Step(n: "3", t: "安装 HTTPS 证书", d: "按连接指引安装证书，再打开需要调试的 App。")
      }.padding(20).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
      Button("连接与证书") { store.showConnection = true }.buttonStyle(.bordered)
    }.padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}
struct Step: View {
  let n: String
  let t: String
  let d: String
  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      Text(n).font(.caption.bold()).frame(width: 22, height: 22).background(
        Color.accentColor.opacity(0.13), in: Circle()
      ).foregroundStyle(.tint)
      VStack(alignment: .leading, spacing: 3) {
        Text(t).font(.callout.weight(.semibold))
        Text(d).font(.callout).foregroundStyle(.secondary)
      }
    }
  }
}
struct SectionBox<C: View>: View {
  let title: String
  @ViewBuilder var content: C
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(.headline)
      VStack(alignment: .leading, spacing: 8) { content }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10).background(
        .quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
  }
}
struct LocalCertificateGuide: View {
  @EnvironmentObject var store: AppStore
  @Environment(\.dismiss) private var dismiss
  static var systemName: String {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
  }
  private var certificate: URL {
    store.certificateDirectory.appendingPathComponent("mitmproxy-ca-cert.cer")
  }
  private var certificateExists: Bool { FileManager.default.fileExists(atPath: certificate.path) }

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack {
        Label("安装本机 HTTPS 证书", systemImage: "checkmark.shield").font(.title2.bold())
        Spacer()
        Button("完成") { dismiss() }
      }
      Text("当前系统：\(Self.systemName)").font(.callout).foregroundStyle(.secondary)
      Text("已根据当前 Mac 显示安装步骤。普通 HTTP 无需证书，HTTPS 需完成安装和信任。")
        .font(.callout)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Step(n: "1", t: "打开证书并添加到钥匙串", d: "点击下方「打开 CA 证书」，在系统弹窗中选择「登录」钥匙串并添加。若证书已存在，直接在「钥匙串访问」中查找 mitmproxy。")
          Button("打开 CA 证书") { store.showLocalCertificate() }
            .buttonStyle(.borderedProminent).disabled(!certificateExists)
          if !certificateExists {
            Text("尚未生成 CA 证书。请先关闭此说明及连接面板，点击「开始抓包」，再回来安装。")
              .font(.callout).foregroundStyle(.orange)
          }
          Step(n: "2", t: "设置为始终信任", d: "在「钥匙串访问」中找到并双击 mitmproxy 证书，展开「信任」，将「使用此证书时」设为「始终信任」。")
          Step(n: "3", t: "保存信任设置", d: "关闭证书详情窗口，按 macOS 提示完成密码或 Touch ID 验证。此步骤需在系统窗口中手动完成。")
          Step(n: "4", t: "开始抓取本机请求", d: "回到星舟，开启「抓取本机请求」，再重启需要调试的浏览器或 App，重新发送请求。")
          Divider()
          Text("证书文件").font(.callout.weight(.semibold))
          Text(certificate.path).font(.caption.monospaced()).textSelection(.enabled)
          Button("复制证书路径") { store.copy(certificate.path) }
          Text("已安装证书后通常无需重复操作；重新生成 CA 后需重新安装。")
            .font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
    }.padding(22).frame(width: 600, height: 650)
  }
}

struct ConnectionView: View {
  @EnvironmentObject var store: AppStore
  @Environment(\.dismiss) var dismiss
  @State var address = ""
  @State var platform = 0
  @State private var target = 0
  @State private var showCertificateGuide = false
  @State private var showSocketHelp = false
  private var configurationLocked: Bool {
    store.state == .running || store.state == .starting || store.state == .stopping
  }
  var body: some View {
    VStack(spacing: 0) {
      HStack {
        VStack(alignment: .leading) {
          Text("连接与证书").font(.title2.bold())
          Text("选择本机或手机，按步骤配置抓包与 HTTPS 证书").foregroundStyle(.secondary)
        }
        Spacer()
        Button("完成") { dismiss() }
      }.padding(22)
      Divider()
      Picker("抓包设备", selection: $target) {
        Label("这台 Mac", systemImage: "desktopcomputer").tag(0)
        Label("手机 / 平板", systemImage: "iphone").tag(1)
      }.labelsHidden().pickerStyle(.segmented).padding(.horizontal, 22).padding(.vertical, 12)
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          SectionBox(title: "代理端口") {
            HStack {
              Text("代理端口").foregroundStyle(.secondary)
              TextField("8080", value: $store.port, format: .number.grouping(.never)).frame(
                width: 80
              ).disabled(configurationLocked)
              Text("抓包时不可修改").font(.caption).foregroundStyle(.secondary)
            }

          }
          if target == 0 {
          SectionBox(title: "原生 MQTT · 本机转发") {
            HStack {
              TextField("mqtt://主机:1883 或 mqtts://主机:8883", text: $store.mqttTarget)
              Text("本机端口")
              TextField("11883", value: $store.mqttPort, format: .number.grouping(.never)).frame(width: 76)
            }.disabled(configurationLocked)
            Text("停抓后填写上游地址，留空关闭。启动后将测试客户端连接到 localhost 和此端口。TLS 客户端需信任星舟 CA。仅本次运行生效。")
              .font(.caption).foregroundStyle(.secondary)
          }
          SectionBox(title: "本机 HTTP/HTTPS 抓包") {
            Toggle("抓取本机请求", isOn: Binding(
              get: { store.localCaptureEnabled }, set: { store.setLocalCapture($0) }
            )).disabled(store.localCaptureBusy || store.isSessionBusy)
            Text("开启时自动启动代理并配置本机网络服务，关闭或停止时恢复原代理。仅捕获遵循系统 HTTP/HTTPS 代理的请求，绕过代理的程序不受此开关控制。")
              .font(.caption).foregroundStyle(.secondary)
            Text("当前系统：\(LocalCertificateGuide.systemName)")
              .font(.caption).foregroundStyle(.secondary)
            Button("安装本机 HTTPS 证书与说明…") { showCertificateGuide = true }
            Text("首次抓取 HTTPS，请按当前 macOS 的说明添加并信任 CA 证书。")
              .font(.caption).foregroundStyle(.secondary)
            DiagnosticsView(port: store.port,
              certificateURL: store.certificateDirectory.appendingPathComponent("mitmproxy-ca-cert.cer"),
              engineRunning: store.state == .running,
              onInstall: { showCertificateGuide = true })
            if store.localProxyRestoreNeeded {
              Button("重试恢复原系统代理") { store.retryLocalProxyRestore() }.disabled(store.localCaptureBusy)
              Button("保留当前代理，停止接管…") { store.keepExternalProxySettings() }.disabled(store.localCaptureBusy)
            }
          }
          } else {
          SectionBox(title: "代理地址") {
            if store.localAddresses.isEmpty {
              Text("未找到局域网地址，请先将 Mac 连接到 Wi-Fi 或有线网络。").font(.callout).foregroundStyle(.orange)
            }
            HStack {
              Text("Mac 地址").foregroundStyle(.secondary)
              Picker("", selection: $address) {
                ForEach(store.localAddresses) { item in
                  Text("\(item.interface) — \(item.address)").tag(item.address)
                }
              }.labelsHidden()
              Button("复制") { store.copy(address) }.disabled(address.isEmpty)
              Button("刷新") { store.refreshAddresses(); repairAddressSelection() }
            }
          }
          Picker("", selection: $platform) {
            Text("iPhone / iPad").tag(0)
            Text("Android").tag(1)
          }.pickerStyle(.segmented)
          Step(n: "1", t: "启动代理", d: "在主窗口点击「开始抓包」。")
          Step(
            n: "2", t: "设置 Wi-Fi 代理",
            d: "在手机当前 Wi-Fi 的详情中，将 HTTP 代理设为「手动」。服务器填写上方 Mac 地址，端口填写 \(store.port)，无需认证。")
          Step(
            n: "3", t: "安装 HTTPS 证书",
            d: platform == 0
              ? "在 Safari 打开 http://mitm.it，下载 iOS 证书。进入「设置 → 通用 → VPN 与设备管理」安装描述文件，再到「通用 → 关于本机 → 证书信任设置」开启该 CA 的完全信任。"
              : "在手机浏览器打开 http://mitm.it 下载 Android 证书，到系统「安全」设置中将其安装为 CA 证书。Android 7 及以上的 App 通常不信任用户 CA，需在待调试 App 的调试网络配置中显式允许。不同手机菜单名称可能不同。"
          )
          HStack {
            Button("长连接诊断") { showSocketHelp = true }
              .popover(isPresented: $showSocketHelp) {
                VStack(alignment: .leading, spacing: 9) {
                  Text("WebSocket 连接诊断").font(.headline)
                  Text("重新打开手机 App 建立新连接。在请求树筛选 WebSocket，选择请求后查看「连接诊断」或「消息」。")
                  Divider()
                  Text("本次抓包观察到的 TLS 错误").font(.subheadline.bold())
                  if store.recentHandshakeErrors.isEmpty {
                    Text("尚未观察到 TLS 错误。若树中也没有握手请求，请确认手机 App 使用了 Wi-Fi 代理，以及 Recording 规则包含该域名。")
                  } else {
                    ScrollView {
                      VStack(alignment: .leading, spacing: 6) {
                        ForEach(store.recentHandshakeErrors.indices, id: \.self) { index in
                          Text(verbatim: store.recentHandshakeErrors[index])
                        }
                      }
                    }.frame(maxHeight: 180)
                  }
                }.font(.callout).padding().frame(width: 350).textSelection(.enabled)
              }
            Label("证书入口", systemImage: "checkmark.shield")
            Text("http://mitm.it").font(.system(.body, design: .monospaced))
            Spacer()
            Button("复制") { store.copy("http://mitm.it") }
          }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
          Text("停止抓包后，请关闭手机的手动代理，以恢复正常联网。\n仅捕获遵循 HTTP 代理的流量；证书锁定与 QUIC 不会自动绕过。").font(.caption)
            .foregroundStyle(.orange)
          }
          DisclosureGroup("高级：抓包引擎") {
          HStack {
            VStack(alignment: .leading) {
              Text("抓包引擎")
              Text(engineDescription).font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if !store.enginePath.isEmpty {
              Button("恢复默认") { store.resetEngine() }.disabled(configurationLocked)
            }
            Button("选择引擎…") { store.chooseEngine() }.disabled(configurationLocked)
          }
          }
        }.padding(22)
      }
    }.frame(width: 600, height: 680).sheet(isPresented: $showCertificateGuide) {
      LocalCertificateGuide()
    }.onAppear {
      store.refreshAddresses()
      repairAddressSelection()
    }.onChange(of: store.localAddresses) { _, _ in repairAddressSelection() }
  }

  private var engineDescription: String {
    let selected = CaptureEngine.discoverExecutable(preferred: store.enginePath)
    if !store.enginePath.isEmpty, selected == store.enginePath { return store.enginePath }
    let name = Bundle.main.bundleURL.pathExtension == "app" ? "星舟内置引擎" : "开发环境中的 mitmdump"
    guard selected != nil else { return "未找到" + name }
    return store.enginePath.isEmpty ? name : "自定义路径已失效，将使用" + name
  }

  private func repairAddressSelection() {
    if !store.localAddresses.contains(where: { $0.address == address }) {
      address = store.localAddresses.first?.address ?? ""
    }
  }
}
