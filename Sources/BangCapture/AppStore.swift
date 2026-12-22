import AppKit
import CryptoKit
import CaptureCore
import Darwin
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppStore: ObservableObject {
  static let shared = AppStore(waitForUpdateHandoff: UpdateRelaunch.isUpdateLaunch)
  lazy var decryptionRules = DecryptionRules(directory: certificateDirectory)
  private let preferences: UserDefaults
  let certificateDirectory: URL

  @Published var paused = false
  @Published var collapseDuplicates = false { didSet { updateFilter() } }
  lazy var recording = Recording(directory: certificateDirectory.appendingPathComponent("Recordings"))
  private(set) var traffic: [String: SocketTraffic] = [:]
  private var onlyMessagesPending = true
  private var publishingMessages = false
  @Published private(set) var flows: [CaptureFlow] = [] {
    didSet {
      // A frame cannot change the tree, HTTP status, methods or request marks.
      if publishingMessages {
        if filteredFlows.count == flows.count && search.isEmpty {
          filteredFlows = flows
        } else if protocolFilter == "mqtt" || search.lowercased().contains("topic:") || search.lowercased().contains("protocol:") {
          updateFilter()
        } else {
          filteredFlows = filteredFlows.compactMap { flowStore.flow(id: $0.id) }
        }
        return
      }
      let structure = flows.map { TreeIdentity(id: $0.id, url: $0.effectiveURL) }
      if structure != sessionTreeIdentity {
        sessionTreeIdentity = structure
        traffic = traffic.filter { flowStore.flow(id: $0.key) != nil }
        sessionTree = RequestTreeSnapshot(flows: flows)
      }
      let methods = Set(flows.map(\.method)).union(Self.commonMethods)
      if methods != Set(methodOptions) { methodOptions = methods.sorted() }
      requestStates = Dictionary(uniqueKeysWithValues: flows.map { ($0.id, RequestVisualState(flow: $0)) })
      annotations = Dictionary(uniqueKeysWithValues: flows.compactMap { flow in flow.annotation.map { (flow.id, $0) } })
      updateFilter()
    }
  }
  @Published private(set) var filteredFlows: [CaptureFlow] = []
  private(set) var sessionTree = RequestTreeSnapshot(flows: [])
  private(set) var visibleTree = RequestTreeSnapshot(flows: [])
  private(set) var requestStates: [String: RequestVisualState] = [:]
  private(set) var annotations: [String: CaptureAnnotation] = [:]
  @Published var pendingMapping: URLMappingRule?
  @Published var pendingLocalMapping: LocalMappingRule?
  @Published var pendingExclusion: CaptureLocationRule?
  @Published var pendingInclusion: CaptureLocationRule?
  @Published var requestToEdit: RequestDraft?
  @Published private(set) var isReplayingRequest = false
  @Published private(set) var pendingBreakpoints: [PendingBreakpoint] = []
  @Published private(set) var submittingBreakpoints: Set<String> = []
  @Published var showBreakpoints = false
  private var replayTask: Task<Void, Never>?
  @Published private(set) var isSessionBusy = false
  private static let commonMethods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "CONNECT", "TRACE"]
  @Published private(set) var methodOptions = AppStore.commonMethods.sorted()
  @Published var selectedID: String?
  @Published var followLatest = false
  @Published private(set) var localProxyHealth: String?
  private struct TreeIdentity: Equatable { let id: String; let url: String }
  private var sessionTreeIdentity: [TreeIdentity] = []
  private var filteredTreeIdentity: [TreeIdentity] = []
  private var sessionRevision: UInt64 = 0 { didSet { updateSessionDirtyState() } }
  private var savedRevision: UInt64 = 0 { didSet { updateSessionDirtyState() } }
  @Published private(set) var sessionFileURL: URL?
  @Published private(set) var recentSessionURLs: [URL]
  @Published private(set) var hasUnsavedSessionChanges = false
  @Published var annotationFilter: CaptureAnnotationFilter = .all { didSet { updateFilter() } }
  @Published private(set) var recoveryEnabled: Bool
  @Published var archiveEnabled = false { didSet { preferences.set(archiveEnabled, forKey: "archiveEnabled") } }
  @Published var retentionDays = 7 { didSet { preferences.set(retentionDays, forKey: "recoveryDays") } }
  private var lastArchive = Date.distantPast
  @Published private(set) var recoveryStatus = "每 15 秒保存有变化的会话"
  private lazy var recoveryFile = SessionRecoveryFile(directory: certificateDirectory.appendingPathComponent("Recovery", isDirectory: true))
  private var recoveryTask: Task<Void, Never>?
  private var recoveryCleanup: Task<Void, Never>?
  private var recoveryGeneration: UInt64 = 0
  private var checkpointRevision: UInt64?
  private var ownsCheckpoint = false
  @Published private(set) var proxySettingsLoadMessage = "引擎未运行；规则将在开始抓包时加载。"
  @Published private(set) var proxySettingsLoadState: RuleLoadState = .stopped
  private var expectedSettingsDigest: String?
  private var proxyMonitorTask: Task<Void, Never>?
  @Published var search = "" {
    didSet { updateFilter() }
  }
  @Published var methodFilter = "" { didSet { updateFilter() } }
  @Published var protocolFilter = "" { didSet { updateFilter() } }
  @Published var statusFilter = "" { didSet { updateFilter() } }
  @Published var hostFilter = "" { didSet { updateFilter() } }
  @Published var state: EngineState = .stopped
  @Published var mqttTarget = ""
  @Published var mqttPort = 11883
  @Published var port: Int
  @Published var showConnection = false
  @Published var showPrivacy = false
  @Published var showFeedback = false
  @Published var showCrashConsent = false
  @Published var showProxySettings = false
  @Published var proxySettingsPage = 0
  @Published private(set) var proxySettings = ProxySettings()
  @Published var notice: String? {
    didSet { scheduleNoticeDismissal() }
  }
  var noticePresentation: NoticePresentation? { notice.map(NoticePresentation.presentation) }
  private var noticeDismissTask: Task<Void, Never>?
  private var noticeRevision: UInt64 = 0
  @Published private(set) var captureLossMessage: String?
  @Published private(set) var isExporting = false
  @Published private(set) var isSavingBody = false
  @Published private(set) var isExportingSocketMessages = false
  @Published private(set) var localAddresses: [LocalAddress] = []
  @Published var enginePath: String
  @Published private(set) var localCaptureEnabled = false
  @Published private(set) var localCaptureBusy = true
  @Published private(set) var localProxyRestoreNeeded = false
  private lazy var systemProxy = SystemProxyManager(backupURL: certificateDirectory.appendingPathComponent("system-proxy-backup.plist"))
  private var localProxyTask: Task<Void, Never>?
  private var startupRecoveryTask: Task<Void, Never>?
  private var startupTask: Task<Void, Never>?
  private var handledCaptureLaunch = false
  private var hasSessionOpenIntent = false
  private var localCaptureRequested = false
  private var isPreparingToQuit = false

  @Published var showLimits = false
  private(set) var limits = Retention()
  private var flowStore = FlowStore()
  var configuredLimits: Retention { Retention.load(preferences) }
  private var packetSecond: Int64 = 0
  private var currentPackets = 0
  private var previousPackets = 0
  var packetRate: Int {
    let elapsed = Int64(Date().timeIntervalSince1970) - packetSecond
    return elapsed == 0 ? previousPackets : elapsed == 1 ? currentPackets : 0
  }
  var usage: String {
    let live = flows.lazy.filter { $0.webSocket?.state == "open" }.count
    return "请求 \(flows.count)/\(limits.rows) · 正文 \(flowStore.retainedBodyBytes >> 20)/\(limits.body) MiB · 长连接 \(live) · 消息 \(flowStore.retainedSocketBytes >> 20)/\(limits.total) MiB · 淘汰 \(flowStore.evictions) 请求 / \(flowStore.droppedMessages) 消息"
  }
  func configure(_ value: Retention) {
    preferences.set([value.rows, value.body, value.count, value.perFlow, value.total], forKey: "captureLimits")
    if flowStore.flows.isEmpty { limits = value; flowStore = value.store; objectWillChange.send() }
  }
  func toggleFavorite() {
    guard let flow = selectedFlow else { return }
    var mark = flow.annotation ?? CaptureAnnotation()
    mark.isFavorite.toggle()
    setAnnotation(mark, for: flow.id)
  }
  func keepFavorites() {
    guard !isPreparingToQuit, !isSessionBusy else { return }
    let saved = flowStore.flows.filter { $0.annotation?.isFavorite == true }
    guard !saved.isEmpty else { return }
    if ownsCheckpoint || recoveryTask != nil { clearRecoverySnapshot() }
    flowStore.clear()
    saved.forEach { flowStore.apply(.init(type: "request", flow: $0)) }
    sessionRevision &+= 1
    flows = flowStore.flows
    if selectedFlow == nil { selectedID = nil }
    captureLossMessage = nil
    scheduleRecoverySnapshot()
  }
  @Published private(set) var recentHandshakeErrors: [String] = []
  private let engine: CaptureEngine
  let crashes: CrashReporter
  private let startupReport: StartupReport
  private var reportTask: Task<Void, Never>?
  private var crashLaunchTask: Task<Void, Never>?

  func startReporting(diagnostics: URL? = nil, startup: @escaping @MainActor (StartupReport) async -> Void = {
    await $0.launch(version: UpdateController.installedVersion)
  }) {
    guard reportTask == nil else { return }
    reportTask = Task { [startupReport] in await startup(startupReport) }
    crashLaunchTask = Task { [weak self, crashes] in
      guard await crashes.launch(diagnostics: diagnostics), !Task.isCancelled,
        let self, !isPreparingToQuit else { return }
      showCrashConsent = true
    }
  }

  func setCrashConsent(_ allow: Bool) {
    do { try crashes.setEnabled(allow) }
    catch { notice = "无法更新诊断设置，请检查本机数据目录权限。" }
  }

  func resendSocketMessage(flowID: String, kind: String, data: Data) throws {
    guard let flow = flows.first(where: { $0.id == flowID }), flow.webSocket?.state == "open" else {
      throw NSError(domain: "StarRaft.Socket", code: 1, userInfo: [NSLocalizedDescriptionKey: "连接已关闭"])
    }
    guard flow.isWebSocket else {
      throw NSError(domain: "StarRaft.Socket", code: 2, userInfo: [NSLocalizedDescriptionKey: "原生 MQTT 暂不支持重发消息。"])
    }
    try engine.sendSocketMessage(flowID: flowID, kind: kind, data: data)
  }

  private var refreshTask: Task<Void, Never>?
  private var exportTask: Task<Void, Error>?
  private var bodySaveTask: Task<Void, Error>?
  private var socketExportTask: Task<Void, Error>?
  private var sessionTask: Task<Void, Never>?
  private var dirty = false

  init(preferences: UserDefaults = .standard,
       certificateDirectory: URL = URL.applicationSupportDirectory.appending(path: "StarRaft", directoryHint: .isDirectory),
       waitForUpdateHandoff: Bool = false, captureEngine: CaptureEngine? = nil) {
    engine = captureEngine ?? CaptureEngine()
    self.preferences = preferences
    limits = Retention.load(preferences)
    flowStore = limits.store
    self.certificateDirectory = certificateDirectory
    crashes = CrashReporter(directory: certificateDirectory)
    startupReport = StartupReport(directory: certificateDirectory)
    port = preferences.object(forKey: "proxyPort") as? Int ?? 8080
    enginePath = preferences.string(forKey: "enginePath") ?? ""
    archiveEnabled = preferences.bool(forKey: "archiveEnabled")
    let days = preferences.integer(forKey: "recoveryDays")
    retentionDays = [1, 3, 7, 14, 30].contains(days) ? days : 7
    recoveryEnabled = preferences.bool(forKey: "sessionRecoveryEnabled")
    recentSessionURLs = (preferences.stringArray(forKey: "recentSessionPaths") ?? []).prefix(10).map { URL(fileURLWithPath: $0) }
    refreshAddresses()
    loadProxySettings()
    engine.onUnexpectedExit = { [weak self] code in
      self?.crashes.engineExited(code, version: UpdateController.installedVersion)
    }
    engine.onEvent = { [weak self] event in
      guard let self else { return }
      if event.type == "breakpoint", let breakpoint = PendingBreakpoint(event: event) {
        if !self.pendingBreakpoints.contains(where: { $0.id == breakpoint.id }) {
          self.pendingBreakpoints.append(breakpoint)
        }
        if !self.paused, self.flowStore.apply(.init(type: "update", flow: breakpoint.flow)) {
          self.sessionRevision &+= 1
          self.flows = self.flowStore.flows
        }
        self.showBreakpoints = true
        return
      }
      if event.type == "breakpointEnd" {
        self.pendingBreakpoints.removeAll { $0.id == event.breakpointID }
        if let id = event.breakpointID { self.submittingBreakpoints.remove(id) }
        if let message = event.message, message != "断点已继续" { self.notice = message }
        return
      }
      if event.type == "breakpointError" {
        if let id = event.breakpointID { self.submittingBreakpoints.remove(id) }
        self.notice = "断点操作失败：" + (event.message ?? "命令被引擎拒绝。")
        return
      }
      if event.type == "connectionDiagnostic", let message = event.message {
        let time = Date().formatted(date: .omitted, time: .standard)
        self.recentHandshakeErrors = Array((["\(time) · \(message)"] + self.recentHandshakeErrors).prefix(12))
        return
      }
      if event.type == "debugWarning" { self.notice = event.message; return }
      if event.type == "proxySettingsStatus" {
        if event.settingsLoaded == true {
          guard event.settingsDigest == self.expectedSettingsDigest else {
            self.proxySettingsLoadMessage = "引擎加载版本与当前界面规则不一致，请重新保存规则。"
            self.proxySettingsLoadState = .failed(self.proxySettingsLoadMessage)
            return
          }
          self.proxySettingsLoadMessage = "引擎已加载当前规则；映射与断点作用于新请求，限速作用于连接。"
          self.proxySettingsLoadState = .loaded
        } else {
          self.proxySettingsLoadMessage = "引擎加载失败，继续使用上次成功规则：" + (event.message ?? "未知错误")
          self.proxySettingsLoadState = .failed(self.proxySettingsLoadMessage)
        }
        return
      }
      if event.type == "captureWarning" {
        let skipped = event.message.flatMap { $0.contains("断点") ? $0 : nil } ?? ""
        self.captureLossMessage = skipped + "抓包事件过载，部分记录未保留，会话可能不完整。网络转发继续进行。" + (event.droppedEvents.map { "本次丢弃 \($0) 个事件。" } ?? "")
        return
      }
      guard event.flow != nil || event.socketMessage != nil else { return }
      if self.paused {
        if self.flowStore.applyPaused(event) {
          self.sessionRevision &+= 1
          self.onlyMessagesPending = false
          self.dirty = true
          self.scheduleRefresh()
        }
        return
      }
      if let message = event.socketMessage, let id = event.flowID {
        self.recording.submit(.init(flowID: id, message: message))
        if self.flowStore.flow(id: id) != nil {
          self.traffic[id, default: SocketTraffic()].add(bytes: message.byteCount, second: Int(Date().timeIntervalSince1970))
        }
      }
      if let packets = event.socketMessage?.mqtt, !packets.isEmpty {
        let second = Int64(Date().timeIntervalSince1970)
        if second != self.packetSecond {
          self.previousPackets = second == self.packetSecond + 1 ? self.currentPackets : 0
          self.currentPackets = 0
          self.packetSecond = second
        }
        self.currentPackets += packets.count
      }
      let changed = self.flowStore.apply(event)
      if self.flowStore.evictedOpenSocketCount > 0 || self.flowStore.unretainedRequestCount > 0 {
        self.captureLossMessage = "记录已达保留上限；\(self.flowStore.evictedOpenSocketCount) 个活跃连接被移除，\(self.flowStore.unretainedRequestCount) 条新请求未保留。被移除连接的后续消息无法显示，网络转发继续。"
      }
      guard changed else { return }
      self.sessionRevision &+= 1
      self.onlyMessagesPending = self.onlyMessagesPending && event.type == "webSocketMessage"
      self.dirty = true
      self.scheduleRefresh()
    }
    engine.onState = { [weak self] state in
      self?.state = state
      if state == .stopped {
        self?.pendingBreakpoints = []
        self?.submittingBreakpoints = []
        self?.proxySettingsLoadMessage = "引擎已停止；规则将在下次开始抓包时加载。"
        self?.proxySettingsLoadState = .stopped
        self?.finishCapture(reason: .stopped)
        if let self { self.flows = self.flowStore.flows }
        self?.notice = "代理已停止。请关闭手机的手动代理，以恢复正常联网。"
      } else if case .failed(let message) = state {
        self?.proxySettingsLoadState = .failed(message)
        self?.proxySettingsLoadMessage = "引擎未运行：" + message
        self?.pendingBreakpoints = []
        self?.submittingBreakpoints = []
        self?.finishCapture(reason: .failed)
        if let self { self.flows = self.flowStore.flows }
        self?.notice = message
        if self?.localCaptureEnabled == true { self?.restoreLocalProxyAfterFailure() }
      }
    }
    if !waitForUpdateHandoff { beginStartupRecovery() }
  }

  private func beginStartupRecovery() {
    localProxyTask = Task { [weak self] in
      guard let self else { return }
      do {
        if try await self.systemProxy.recover() { self.notice = "已恢复上次退出前保存的系统代理配置。" }
      } catch {
        self.localProxyRestoreNeeded = true
        self.notice = "系统代理恢复失败：\(error.localizedDescription)。请点击「重试恢复」。"
      }
      self.localCaptureBusy = false
    }
    startupRecoveryTask = localProxyTask
    proxyMonitorTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        guard !Task.isCancelled, let self else { return }
        guard self.localCaptureEnabled, !self.localCaptureBusy, !self.isPreparingToQuit else { continue }
        do { self.localProxyHealth = try await self.systemProxy.status(port: self.port) }
        catch { self.localProxyHealth = "无法检查系统代理：\(error.localizedDescription)" }
      }
    }
  }

  func startCaptureOnLaunch() {
    guard !handledCaptureLaunch, !isPreparingToQuit else { return }
    handledCaptureLaunch = true
    if startupRecoveryTask == nil { beginStartupRecovery() }
    let recovery = startupRecoveryTask
    startupTask = Task { [weak self] in
      await recovery?.value
      guard !Task.isCancelled, let self, !self.isPreparingToQuit,
        !self.hasSessionOpenIntent, !self.localCaptureBusy,
        !self.localProxyRestoreNeeded, !self.isSessionBusy, self.state == .stopped else { return }
      if self.recoveryEnabled {
        let generation = self.recoveryGeneration
        do {
          let snapshot = try await self.recoveryFile.load(retention: Double(self.retentionDays) * 86400)
          guard !Task.isCancelled, !self.hasSessionOpenIntent, !self.isPreparingToQuit,
            !self.isSessionBusy, self.state == .stopped, self.flows.isEmpty else { return }
          if self.recoveryEnabled, self.recoveryGeneration == generation, let snapshot, !snapshot.isEmpty {
            self.installSession(snapshot)
            self.ownsCheckpoint = true
            self.checkpointRevision = self.sessionRevision &+ 1
            self.sessionRevision &+= 1
            self.recoveryStatus = "已恢复上次会话"
            self.notice = "已恢复上次异常退出前的 \(snapshot.count) 条记录。可保存会话或继续抓包。"
            return
          }
        } catch {
          self.recoveryStatus = "读取恢复快照失败：\(error.localizedDescription)"
          self.notice = self.recoveryStatus
          return
        }
      }
      self.start()
    }
  }

  var selectedFlow: CaptureFlow? { flows.first { $0.id == selectedID } }
  private func updateSessionDirtyState() {
    let changed = sessionRevision != savedRevision
    if hasUnsavedSessionChanges != changed { hasUnsavedSessionChanges = changed }
    if changed { scheduleRecoverySnapshot() }
  }
  private func finishCapture(reason: CaptureEndReason) {
    if flowStore.finishCapture(reason: reason) { sessionRevision &+= 1 }
  }
  private func updateFilter() {
    if !collapseDuplicates, search.isEmpty, methodFilter.isEmpty, statusFilter.isEmpty, hostFilter.isEmpty,
      protocolFilter.isEmpty, annotationFilter == .all {
      filteredFlows = flows
      visibleTree = sessionTree
      filteredTreeIdentity = sessionTreeIdentity
      return
    }
    filteredFlows = FlowActions.filter(flows, query: search, method: methodFilter, status: statusFilter,
      host: hostFilter, protocolFilter: protocolFilter, annotation: annotationFilter)
    if collapseDuplicates {
      let groups = RequestGroups(filteredFlows)
      visibleTree = RequestTreeSnapshot(flows: groups.rows, counts: groups.counts)
      filteredTreeIdentity = []
      return
    }
    let identity = filteredFlows.map { TreeIdentity(id: $0.id, url: $0.effectiveURL) }
    if identity != filteredTreeIdentity || identity.isEmpty {
      filteredTreeIdentity = identity
      visibleTree = filteredFlows.count == flows.count ? sessionTree : RequestTreeSnapshot(flows: filteredFlows)
    }
  }

  func refreshAddresses() { localAddresses = Self.interfaceAddresses() }

  var proxySettingsFile: URL { certificateDirectory.appendingPathComponent("proxy-settings.json") }

  private func loadProxySettings() {
    guard FileManager.default.fileExists(atPath: proxySettingsFile.path) else { return }
    do {
      let attributes = try FileManager.default.attributesOfItem(atPath: proxySettingsFile.path)
      guard (attributes[.size] as? NSNumber)?.intValue ?? 0 <= 1024 * 1024 else {
        throw CocoaError(.fileReadTooLarge)
      }
      let data = try Data(contentsOf: proxySettingsFile)
      let settings = try JSONDecoder().decode(ProxySettings.self, from: data)
      try settings.validate()
      proxySettings = settings
      expectedSettingsDigest = Self.digest(data)
    } catch { notice = "读取代理规则失败：\(error.localizedDescription)。请在代理规则中检查并重新保存。" }
  }

  @discardableResult func saveProxySettings(_ settings: ProxySettings) -> Bool {
    do {
      try settings.validate()
      try FileManager.default.createDirectory(at: certificateDirectory, withIntermediateDirectories: true)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      let data = try encoder.encode(settings)
      guard data.count <= 1024 * 1024 else { throw CocoaError(.fileWriteOutOfSpace) }
      try data.write(to: proxySettingsFile, options: .atomic)
      proxySettings = settings
      expectedSettingsDigest = Self.digest(data)
      proxySettingsLoadMessage = state == .running ? "规则已保存，等待引擎确认加载…" : "规则已保存；引擎开始抓包时加载。"
      proxySettingsLoadState = state == .running || state == .starting ? .pending : .stopped
      notice = "代理规则已保存；加载状态可在代理规则面板查看。"
      return true
    } catch {
      notice = "保存代理规则失败：\(error.localizedDescription)"
      return false
    }
  }

  func start() {
    guard startupRecoveryTask != nil, !isPreparingToQuit, !isSessionBusy, !localProxyRestoreNeeded,
      state != .starting, state != .running, state != .stopping else { return }
    guard (1024...65535).contains(port) else {
      notice = "请输入 1024–65535 之间的代理端口。"
      return
    }
    let mqttMode: String?
    do { mqttMode = try MQTTListener.mode(target: mqttTarget, port: mqttPort, proxyPort: port) }
    catch { notice = error.localizedDescription; return }
    preferences.set(port, forKey: "proxyPort")
    preferences.set(enginePath, forKey: "enginePath")
    notice = nil
    if !FileManager.default.fileExists(atPath: proxySettingsFile.path) {
      guard saveProxySettings(proxySettings) else { return }
      notice = nil
    }
    proxySettingsLoadMessage = "等待引擎确认加载当前规则…"
    proxySettingsLoadState = .pending
    recentHandshakeErrors = []
    engine.start(
      port: port, executable: enginePath.isEmpty ? nil : enginePath,
      confDirectory: certificateDirectory, proxySettingsFile: proxySettingsFile, mqttMode: mqttMode)
  }

  func stop() {
    guard !isPreparingToQuit, !localCaptureBusy else { return }
    if localCaptureEnabled || localProxyRestoreNeeded {
      localCaptureRequested = false
      localCaptureBusy = true
      localProxyTask = Task { [weak self] in
        guard let self else { return }
        if await self.restoreLocalProxy() { self.engine.stop() }
        self.localCaptureBusy = false
      }
    } else { engine.stop() }
  }

  func setLocalCapture(_ enabled: Bool) {
    guard !isPreparingToQuit, !localCaptureBusy else { return }
    localCaptureRequested = enabled
    localCaptureBusy = true
    localProxyTask = Task { [weak self] in
      guard let self else { return }
      defer { self.localCaptureBusy = false }
      if !enabled { _ = await self.restoreLocalProxy(); return }
      guard !self.localProxyRestoreNeeded else {
        _ = await self.restoreLocalProxy()
        return
      }
      if self.state != .running { self.start() }
      for _ in 0..<300 {
        if self.state != .starting { break }
        try? await Task.sleep(for: .milliseconds(50))
      }
      guard self.localCaptureRequested, self.state == .running else {
        self.localCaptureRequested = false
        self.notice = "代理引擎未就绪，本机代理配置没有更改。"
        return
      }
      do {
        let count = try await self.systemProxy.enable(port: self.port)
        self.localCaptureEnabled = true
        self.notice = "已开启本机 HTTP/HTTPS 抓包（\(count) 个网络服务）。首次抓取 HTTPS 请在「连接与证书」中检查本机 CA。"
        if self.state != .running || !self.localCaptureRequested { _ = await self.restoreLocalProxy() }
      } catch {
        self.localCaptureRequested = false
        self.notice = "开启本机抓包失败：\(error.localizedDescription)"
        // Recover any partial transaction before permitting another start.
        do { _ = try await self.systemProxy.recover() }
        catch { self.localProxyRestoreNeeded = true; self.notice = "本机代理恢复失败：\(error.localizedDescription)" }
      }
    }
  }

  func retryLocalProxyRestore() { setLocalCapture(false) }
  func keepExternalProxySettings() {
    guard !localCaptureBusy, !isPreparingToQuit else { return }
    let alert = NSAlert()
    alert.messageText = "保留当前系统代理设置？"
    alert.informativeText = "仅当当前代理已不再指向星舟时才能停止接管。原配置备份会归档保留，不修改当前系统代理。"
    alert.addButton(withTitle: "保留当前设置")
    alert.addButton(withTitle: "取消")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    localCaptureBusy = true
    localProxyTask = Task { [weak self] in
      guard let self else { return }
      defer { self.localCaptureBusy = false }
      do {
        let archive = try await self.systemProxy.abandonRecovery()
        self.localCaptureEnabled = false
        self.localCaptureRequested = false
        self.localProxyRestoreNeeded = false
        self.notice = "已保留当前系统代理，星舟停止接管。" + (archive.map { "原配置归档为 \($0.lastPathComponent)。" } ?? "")
      } catch { self.notice = "无法停止接管：\(error.localizedDescription)" }
    }
  }
  private func restoreLocalProxy() async -> Bool {
    // A delayed update launch may be quitting after rollback. The running
    // original process still owns any proxy backup until handoff succeeds.
    guard startupRecoveryTask != nil else { return true }
    do {
      try await systemProxy.disable()
      localCaptureEnabled = false
      localCaptureRequested = false
      localProxyRestoreNeeded = false
      notice = "本机抓包已关闭，已恢复原系统代理配置。"
      return true
    } catch {
      localProxyRestoreNeeded = true
      notice = "系统代理恢复失败：\(error.localizedDescription)。请点击「重试恢复」，或检查系统网络代理设置。"
      return false
    }
  }
  private func restoreLocalProxyAfterFailure() {
    guard !localCaptureBusy else { return }
    localCaptureBusy = true
    localProxyTask = Task { [weak self] in
      guard let self else { return }
      _ = await self.restoreLocalProxy()
      self.localCaptureBusy = false
    }
  }
  func prepareToQuit(beforeShutdown: @MainActor () async -> Bool = { true }) async -> Bool {
    guard !isPreparingToQuit else { return false }
    isPreparingToQuit = true
    defer { if !isPreparingToQuit { scheduleRecoverySnapshot() } }
    // A file panel has no worker yet. Let the user finish it before quitting.
    if (isSessionBusy && sessionTask == nil) || (isExporting && exportTask == nil) || (isSavingBody && bodySaveTask == nil) || (isExportingSocketMessages && socketExportTask == nil) {
      notice = "请先完成或取消当前文件选择，再退出星舟。"
      isPreparingToQuit = false
      return false
    }
    await sessionTask?.value
    replayTask?.cancel()
    await replayTask?.value
    _ = await exportTask?.result
    _ = await bodySaveTask?.result
    _ = await socketExportTask?.result
    if !flowStore.flows.isEmpty, sessionRevision != savedRevision {
      let alert = NSAlert()
      alert.messageText = "退出前保存抓包会话？"
      alert.informativeText = "当前会话有未保存的记录或更新。会话文件包含原始请求及凭证。"
      alert.addButton(withTitle: "保存快照并退出")
      alert.addButton(withTitle: "不保存并退出")
      alert.addButton(withTitle: "取消")
      let response = alert.runModal()
      if response == .alertThirdButtonReturn { isPreparingToQuit = false; return false }
      if response == .alertFirstButtonReturn {
        let panel = NSSavePanel()
        panel.title = "保存会话并退出"
        panel.nameFieldStringValue = "star-raft.starraft"
        panel.allowedContentTypes = [UTType(filenameExtension: "starraft") ?? .json]
        let accepted = await withCheckedContinuation { continuation in
          panel.begin { continuation.resume(returning: $0 == .OK) }
        }
        guard accepted, let url = panel.url else { isPreparingToQuit = false; return false }
        let password = protectedSession ? sessionPassword(creating: true) : nil
        if protectedSession && password == nil { isPreparingToQuit = false; return false }
        let snapshot = flowStore.flows
        do {
          try await Task.detached(priority: .utility) {
            let data = try CaptureSessionCodec.data(for: snapshot)
            let content = try password.map { try SessionEnvelope.seal(data, password: $0) } ?? data
            try content.write(to: url, options: .atomic)
          }.value
        } catch {
          notice = "保存失败，已取消退出：\(error.localizedDescription)"
          isPreparingToQuit = false
          return false
        }
      }
    }
    localCaptureRequested = false
    await localProxyTask?.value
    localCaptureBusy = true
    let restored = await restoreLocalProxy()
    localCaptureBusy = false
    // Commit an update only after saving and restoring the proxy. Keep recovery
    // data and the running engine available if installation has to roll back.
    guard restored, await beforeShutdown() else {
      isPreparingToQuit = false
      return false
    }
    if ownsCheckpoint || recoveryTask != nil { clearRecoverySnapshot() }
    await recoveryCleanup?.value
    return true
  }
  func shutdown() {
    reportTask?.cancel()
    crashLaunchTask?.cancel()
    crashes.stop()
    recoveryTask?.cancel()
    replayTask?.cancel()
    startupTask?.cancel()
    engine.shutdown()
    recording.finish()
    refreshTask?.cancel()
    exportTask?.cancel()
    bodySaveTask?.cancel()
    socketExportTask?.cancel()
    sessionTask?.cancel()
    proxyMonitorTask?.cancel()
    noticeDismissTask?.cancel()
  }

  private func scheduleNoticeDismissal() {
    noticeDismissTask?.cancel()
    noticeDismissTask = nil
    noticeRevision &+= 1
    guard let notice, let delay = NoticePresentation.presentation(for: notice).autoDismissAfter else { return }
    let revision = noticeRevision
    noticeDismissTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      guard !Task.isCancelled, let self, self.noticeRevision == revision else { return }
      self.notice = nil
    }
  }
  func toggleCapture() { state == .running ? stop() : start() }

  func clear() {
    guard !isPreparingToQuit, !isSessionBusy else { return }
    resetSession()
  }

  private func resetSession() {
    if ownsCheckpoint || recoveryTask != nil { clearRecoverySnapshot() }
    recentHandshakeErrors = []
    limits = configuredLimits
    flowStore = limits.store
    flows = []
    selectedID = nil
    dirty = false
    onlyMessagesPending = true
    captureLossMessage = nil
    sessionRevision &+= 1
    savedRevision = sessionRevision
    protectedSession = false
    sessionFileURL = nil
  }

  func markMessage(_ id: String, flowID: String, annotation: CaptureAnnotation) -> Bool {
    guard !isSessionBusy, !isPreparingToQuit, flowStore.markMessage(id, in: flowID, with: annotation) else { return false }
    sessionRevision &+= 1
    flows = flowStore.flows
    scheduleRecoverySnapshot()
    return true
  }

  func clearSocketMessages(for id: String) {
    guard !isPreparingToQuit, !isSessionBusy, flowStore.clearSocketMessages(for: id) else { return }
    sessionRevision &+= 1
    flows = flowStore.flows
  }

  func setAnnotation(_ annotation: CaptureAnnotation, for id: String) {
    guard !isPreparingToQuit, !isSessionBusy, flowStore.annotate(id, with: annotation) else { return }
    sessionRevision &+= 1
    flows = flowStore.flows
  }

  func setRecoveryEnabled(_ enabled: Bool) {
    guard !isPreparingToQuit, enabled != recoveryEnabled else { return }
    recoveryEnabled = enabled
    preferences.set(enabled, forKey: "sessionRecoveryEnabled")
    if enabled {
      checkpointRevision = nil
      recoveryStatus = "每 15 秒保存有变化的会话"
      scheduleRecoverySnapshot()
    } else {
      clearRecoverySnapshot()
    }
  }

  func clearHistory() {
    clearRecoverySnapshot()
    clearRecentSessions()
    RequestLibrary.shared.history = []
    preferences.removeObject(forKey: "savedCaptureFilters")
    Task {
      do { try await recoveryFile.clearArchives() }
      catch { notice = "清理历史归档失败：" + error.localizedDescription }
    }
  }

  func clearRecoverySnapshot() {
    recoveryTask?.cancel()
    recoveryTask = nil
    recoveryGeneration &+= 1
    checkpointRevision = sessionRevision
    ownsCheckpoint = false
    let generation = recoveryGeneration
    recoveryCleanup = Task { [weak self, recoveryFile] in
      do {
        try await recoveryFile.discard(generation: generation)
        if self?.recoveryGeneration == generation { self?.recoveryStatus = "已清理恢复快照" }
      } catch {
        if self?.recoveryGeneration == generation {
          self?.recoveryStatus = "清理恢复快照失败：\(error.localizedDescription)"
          self?.notice = self?.recoveryStatus
        }
      }
    }
  }

  private func scheduleRecoverySnapshot() {
    guard !protectedSession, recoveryEnabled, recoveryTask == nil, !isPreparingToQuit,
      sessionRevision != savedRevision, checkpointRevision != sessionRevision, !flowStore.flows.isEmpty else { return }
    let generation = recoveryGeneration
    recoveryTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(15)) } catch { return }
      guard let self, self.recoveryGeneration == generation else { return }
      guard !self.protectedSession, !self.isPreparingToQuit, self.sessionRevision != self.savedRevision else {
        self.recoveryTask = nil
        return
      }
      let revision = self.sessionRevision
      self.ownsCheckpoint = true
      do {
        try await self.recoveryFile.save(self.flowStore.flows, generation: generation)
        guard self.recoveryGeneration == generation else { return }
        if self.archiveEnabled && !self.protectedSession && Date().timeIntervalSince(self.lastArchive) >= 300 {
          try await self.recoveryFile.archive(generation: generation)
          guard self.recoveryGeneration == generation else { return }
          self.lastArchive = Date()
        }
        self.checkpointRevision = revision
        self.recoveryStatus = "最近快照 " + Date().formatted(date: .omitted, time: .standard)
      } catch {
        guard self.recoveryGeneration == generation else { return }
        let message = "自动保存失败：\(error.localizedDescription)"
        if self.recoveryStatus != message { self.notice = message }
        self.recoveryStatus = message
      }
      self.recoveryTask = nil
      self.scheduleRecoverySnapshot()
    }
  }

  private func installSession(_ restored: [CaptureFlow]) {
    // A smaller local preference must never silently trim an imported document.
    limits.rows = max(limits.rows, restored.count)
    limits.count = max(limits.count, restored.map { $0.socketMessages?.count ?? 0 }.max() ?? 0)
    let sizes = restored.map { ($0.socketMessages ?? []).reduce(0) { $0 + $1.retainedBytes } }
    func mib(_ bytes: Int) -> Int { (bytes + 1048575) >> 20 }
    limits.perFlow = max(limits.perFlow, mib(sizes.max() ?? 0))
    limits.total = max(limits.total, mib(sizes.reduce(0, +)))
    limits.body = max(limits.body, mib(restored.reduce(0) { $0 + ($1.requestBody?.retainedBytes ?? 0) + ($1.responseBody?.retainedBytes ?? 0) }))
    flowStore = limits.store
    traffic.removeAll()
    restored.forEach { flowStore.apply(.init(type: "request", flow: $0)) }
    flowStore.finishCapture(reason: .snapshot)
    flows = flowStore.flows
  }

  private func scheduleRefresh() {
    guard refreshTask == nil else { return }
    refreshTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(100))
      guard !Task.isCancelled, let self else { return }
      if self.dirty {
        self.publishingMessages = self.onlyMessagesPending
        self.flows = self.flowStore.flows
        self.publishingMessages = false
        self.onlyMessagesPending = true
        self.dirty = false
        if let id = self.selectedID, !self.flows.contains(where: { $0.id == id }) {
          self.selectedID = nil
        }
      }
      self.refreshTask = nil
    }
  }

  func removeRequests(_ ids: Set<String>) {
    guard !isSessionBusy, !isPreparingToQuit else { return }
    let removed = flowStore.removeRequests(ids)
    guard removed > 0 else { notice = "没有可移除的记录"; return }
    if ownsCheckpoint || recoveryTask != nil { clearRecoverySnapshot() }
    flows = flowStore.flows
    if selectedFlow == nil { selectedID = nil }
    sessionRevision &+= 1
    if flows.isEmpty { savedRevision = sessionRevision }
    scheduleRecoverySnapshot()
    notice = "已删除 \(removed) 条请求"
  }

  func exportHAR(redactSensitive: Bool = true, selection: [CaptureFlow]? = nil) {
    guard !isPreparingToQuit, !isExporting else { return }
    // Keep the exact visible snapshot at invocation, even if capture/search changes in the panel.
    let snapshot = selection ?? filteredFlows
    guard !snapshot.isEmpty else { return }
    let mode = redactSensitive ? "脱敏" : "完整"
    isExporting = true
    let panel = NSSavePanel()
    panel.title = selection == nil ? "导出当前筛选的请求" : "导出选中的请求"
    panel.message = "导出点击时的 \(snapshot.count) 条请求\(mode)快照；后续抓到的请求不包含在内。"
    panel.nameFieldStringValue = redactSensitive ? "star-raft-redacted" : "star-raft"
    panel.allowedContentTypes = [UTType(filenameExtension: "har") ?? .json]
    panel.begin { [weak self] response in
      guard let self else { return }
      guard response == .OK, let url = panel.url else {
        self.isExporting = false
        return
      }
      self.notice = "正在导出 \(snapshot.count) 条请求\(mode)快照…"
      let worker = Task.detached(priority: .utility) {
        try Task.checkCancellation()
        let data = try HARExporter.data(for: snapshot, redactSensitive: redactSensitive)
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
      }
      self.exportTask = worker
      Task { [weak self] in
        let result = await worker.result
        guard let self else { return }
        self.exportTask = nil
        self.isExporting = false
        switch result {
        case .success:
          self.notice = "已导出 \(snapshot.count) 条请求\(mode)快照至 \(url.lastPathComponent)。HAR 包含请求和响应内容，请妥善保存。"
        case .failure(let error):
          if !(error is CancellationError) {
            self.notice = "导出失败：\(error.localizedDescription)"
          }
        }
      }
    }
  }

  func copy(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
  }

  func copyRequest(_ flow: CaptureFlow, option: RequestCopyOption) {
    do { copy(try option.text(for: flow)) }
    catch { notice = error.localizedDescription }
  }

  func prepareReplay(_ flow: CaptureFlow) {
    do { requestToEdit = try RequestDraft(flow: flow) }
    catch { notice = "无法编辑此请求：\(error.localizedDescription)" }
  }

  func repeatRequest(_ flow: CaptureFlow) {
    do { replayRequest(try RequestDraft(flow: flow)) }
    catch { notice = "无法重发此请求：\(error.localizedDescription)" }
  }

  func replayRequest(_ draft: RequestDraft) {
    guard state == .running, !isReplayingRequest, !isPreparingToQuit else {
      notice = "请先开始抓包，并等待当前重发完成。"; return
    }
    do { try draft.validate() } catch { notice = error.localizedDescription; return }
    RequestLibrary.shared.record(draft)
    isReplayingRequest = true
    let replayPort = port
    let certificate = certificateDirectory.appendingPathComponent("mitmproxy-ca-cert.pem")
    replayTask = Task { [weak self] in
      do {
        let status = try await ReplayClient.send(draft, port: replayPort, certificate: certificate)
        self?.notice = "请求已重发，HTTP \(status)。新记录可在左侧查看。"
      } catch { if !Task.isCancelled { self?.notice = "重发失败：\(error.localizedDescription)" } }
      self?.isReplayingRequest = false
      self?.replayTask = nil
    }
  }

  func resolveBreakpoint(_ pending: PendingBreakpoint, command: BreakpointCommand) {
    guard pendingBreakpoints.contains(where: { $0.id == pending.id }) else {
      notice = "此断点已结束。"; return
    }
    guard !submittingBreakpoints.contains(pending.id) else { return }
    do {
      try engine.resolveBreakpoint(id: pending.id, command: command.data())
      submittingBreakpoints.insert(pending.id)
    } catch { notice = "断点操作失败：\(error.localizedDescription)" }
  }

  @Published private(set) var protectedSession = false
  func saveSession(encrypt: Bool = false, omitBodies: Bool = false, favoritesOnly: Bool = false) {
    guard !isPreparingToQuit, !isSessionBusy, !flowStore.flows.isEmpty else { return }
    let protect = encrypt || protectedSession
    let password = protect ? sessionPassword(creating: true) : nil
    if protect && password == nil { return }
    let snapshot = favoritesOnly ? flowStore.flows.filter { $0.annotation?.isFavorite == true } : flowStore.flows
    guard !snapshot.isEmpty else { notice = "没有收藏记录"; return }
    let revision = sessionRevision
    let panel = NSSavePanel()
    panel.title = "保存抓包会话"
    panel.nameFieldStringValue = favoritesOnly ? "favorites.starraft" : omitBodies ? "headers.starraft" : protect ? "protected.starraft" : (sessionFileURL?.lastPathComponent ?? "star-raft.starraft")
    panel.allowedContentTypes = [UTType(filenameExtension: "starraft") ?? .json]
    panel.message = "保存点击时的 \(snapshot.count) 条记录及已捕获正文，包含原始凭证和敏感内容，请妥善保存。"
    if omitBodies { panel.message = "仅保存请求与响应元数据和请求标记。URL 和请求头可能含凭证。" }
    isSessionBusy = true
    panel.begin { [weak self] response in
      guard let self else { return }
      guard response == .OK, let url = panel.url else { self.isSessionBusy = false; return }
      self.sessionTask = Task { [weak self] in
        let worker = Task.detached(priority: .utility) {
          let content = try CaptureSessionCodec.data(for: snapshot, omitBodies: omitBodies)
          let data = try password.map { try SessionEnvelope.seal(content, password: $0) } ?? content
          try Task.checkCancellation()
          try data.write(to: url, options: .atomic)
        }
        let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
        guard let self else { return }
        self.isSessionBusy = false
        self.sessionTask = nil
        switch result {
        case .success:
          if omitBodies || favoritesOnly { self.notice = "已保存所选记录，当前会话仍可单独保存。"; return }
          self.protectedSession = protect
          self.savedRevision = revision
          if protect || revision == self.sessionRevision, self.ownsCheckpoint || self.recoveryTask != nil { self.clearRecoverySnapshot() }
          self.sessionFileURL = url
          self.rememberSession(url)
          self.notice = "已保存 \(snapshot.count) 条记录至 \(url.lastPathComponent)。"
        case .failure(let error): self.notice = "保存会话失败：\(error.localizedDescription)"
        }
      }
    }
  }

  func openSession() {
    guard !isPreparingToQuit, !isSessionBusy, state != .running, state != .starting, state != .stopping else { return }
    let panel = NSOpenPanel()
    panel.title = "打开抓包会话"
    panel.allowedContentTypes = [UTType(filenameExtension: "starraft") ?? .json, .json]
    panel.allowsMultipleSelection = false
    panel.message = "打开后替换当前记录，不启动代理；仅打开可信的会话文件。"
    isSessionBusy = true
    panel.begin { [weak self] response in
      guard let self else { return }
      guard response == .OK, let url = panel.url else { self.isSessionBusy = false; return }
      self.isSessionBusy = false
      self.openSession(at: url)
    }
  }

  func openSession(at url: URL) {
    hasSessionOpenIntent = true
    guard url.isFileURL else { notice = "仅支持打开本机会话文件。"; return }
    guard !isPreparingToQuit, !isSessionBusy else { notice = "请先完成当前会话操作。"; return }
    guard state != .running, state != .starting, state != .stopping else {
      notice = "请先停止抓包，再打开会话文件；当前记录保持不变。"; return
    }
    if !self.flows.isEmpty {
        let alert = NSAlert()
        alert.messageText = "替换当前抓包记录？"
        alert.informativeText = "未保存的当前记录将被替换，请先保存需要保留的会话。"
        alert.addButton(withTitle: "打开并替换")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
      }
      self.isSessionBusy = true
      self.sessionTask = Task { [weak self] in
        let worker = Task.detached(priority: .utility) {
          let handle = try FileHandle(forReadingFrom: url)
          defer { try? handle.close() }
          let data = try handle.read(upToCount: SessionEnvelope.limit + 1) ?? Data()
          try Task.checkCancellation()
          if SessionEnvelope.encrypted(data) {
            guard let password = await self?.sessionPassword(creating: false) else { throw CancellationError() }
            return (try CaptureSessionCodec.flows(from: SessionEnvelope.open(data, password: password)), true)
          }
          return (try CaptureSessionCodec.flows(from: data), false)
        }
        let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
        guard !Task.isCancelled, let self else { return }
        self.isSessionBusy = false
        self.sessionTask = nil
        switch result {
        case .success(let document):
          let (restored, protectedFile) = document
          guard self.state != .running, self.state != .starting, self.state != .stopping else {
            self.notice = "抓包已启动，取消替换会话以保留新记录。"
            return
          }
          // A quit request may be awaiting this worker. Replace atomically even
          // then; the UI-only clear guard must not turn replacement into append.
          self.resetSession()
          self.installSession(restored)
          self.protectedSession = protectedFile
          self.sessionFileURL = url
          self.savedRevision = self.sessionRevision
          self.rememberSession(url)
          self.search = ""; self.methodFilter = ""; self.statusFilter = ""; self.hostFilter = ""; self.protocolFilter = ""
          self.annotationFilter = .all
          self.notice = "已打开 \(restored.count) 条记录，正文保留预算为 \(self.limits.body) MiB。"
        case .failure(let error) where error is CancellationError: break
        case .failure(let error): self.notice = "打开会话失败：\(error.localizedDescription)"
        }
      }
  }

  private static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private func rememberSession(_ url: URL) {
    let normalized = url.standardizedFileURL
    recentSessionURLs = Array(([normalized] + recentSessionURLs.filter { $0.standardizedFileURL != normalized }).prefix(10))
    preferences.set(recentSessionURLs.map(\.path), forKey: "recentSessionPaths")
    NSDocumentController.shared.noteNewRecentDocumentURL(normalized)
  }

  func clearRecentSessions() {
    recentSessionURLs = []
    preferences.removeObject(forKey: "recentSessionPaths")
    NSDocumentController.shared.clearRecentDocuments(nil)
  }

  func exportSocketMessages(_ flow: CaptureFlow, messages: [SocketMessage]) {
    guard !isPreparingToQuit, !isExportingSocketMessages else { return }
    isExportingSocketMessages = true
    let panel = NSSavePanel()
    let capacity = limits
    panel.title = "导出长连接消息"
    panel.nameFieldStringValue = "socket-messages.json"
    panel.allowedContentTypes = [.json]
    panel.message = "导出当前显示的 \(messages.count) 条消息快照及连接信息，可能包含凭证和敏感内容。"
    panel.begin { [weak self] response in
      guard let self else { return }
      guard response == .OK, let url = panel.url else { self.isExportingSocketMessages = false; return }
      let worker = Task.detached(priority: .utility) {
        try Task.checkCancellation()
        let data = try SocketMessagesExport.encode(flow: flow, messages: messages, count: capacity.count, perFlow: capacity.perFlow, total: capacity.total)
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
      }
      self.socketExportTask = worker
      Task { [weak self] in
        let result = await worker.result
        guard let self else { return }
        self.socketExportTask = nil
        self.isExportingSocketMessages = false
        switch result {
        case .success: self.notice = "已导出 \(messages.count) 条消息至 \(url.lastPathComponent)。"
        case .failure(let error): self.notice = "导出消息失败：\(error.localizedDescription)"
        }
      }
    }
  }

  func saveBody(_ body: CapturedBody) {
    guard !isPreparingToQuit, !isSavingBody, body.text != nil || body.base64 != nil else { return }
    isSavingBody = true
    let panel = NSSavePanel()
    panel.title = "保存已捕获正文"
    let encodingNote = body.text != nil ? "文本统一保存为 UTF-8。" : "二进制保存已捕获的字节。"
    panel.message = (body.truncated ? "正文不完整，仅保存当前已捕获的部分。" : "保存当前正文快照。") + encodingNote
    let mime = body.mimeType.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
    let fileExtension = UTType(mimeType: mime)?.preferredFilenameExtension ?? "bin"
    panel.nameFieldStringValue = "body.\(fileExtension)"
    panel.begin { [weak self] response in
      guard let self else { return }
      guard response == .OK, let url = panel.url else {
        self.isSavingBody = false
        return
      }
      let worker = Task.detached(priority: .utility) {
        try Task.checkCancellation()
        guard let data = FlowActions.bodyData(body) else {
          throw CocoaError(.fileReadCorruptFile)
        }
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
      }
      self.bodySaveTask = worker
      Task { [weak self] in
        let result = await worker.result
        guard let self else { return }
        self.bodySaveTask = nil
        self.isSavingBody = false
        switch result {
        case .success:
          self.notice = "已保存\(body.truncated ? "已捕获的部分正文" : "正文")至 \(url.lastPathComponent)。"
        case .failure(let error):
          if !(error is CancellationError) {
            self.notice = "保存正文失败：\(error.localizedDescription)"
          }
        }
      }
    }
  }

  func chooseEngine() {
    guard state != .running, state != .starting, state != .stopping else { return }
    let panel = NSOpenPanel()
    panel.title = "选择 mitmdump 可执行文件"
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.showsHiddenFiles = true
    panel.allowsMultipleSelection = false
    panel.begin { [weak self] response in
      guard response == .OK, let url = panel.url else { return }
      guard FileManager.default.isExecutableFile(atPath: url.path) else {
        self?.notice = "请选择可执行的 mitmdump 文件。"
        return
      }
      self?.enginePath = url.path
      self?.preferences.set(url.path, forKey: "enginePath")
    }
  }

  func resetEngine() {
    guard state != .running, state != .starting, state != .stopping else { return }
    enginePath = ""
    preferences.removeObject(forKey: "enginePath")
  }

  private static func interfaceAddresses() -> [LocalAddress] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return [] }
    defer { freeifaddrs(head) }
    var result: [(String, String)] = []
    var pointer: UnsafeMutablePointer<ifaddrs>? = first
    while let current = pointer {
      defer { pointer = current.pointee.ifa_next }
      guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
        continue
      }
      let flags = Int32(current.pointee.ifa_flags)
      let name = String(cString: current.pointee.ifa_name)
      guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
        !name.hasPrefix("utun"), !name.hasPrefix("awdl"), !name.hasPrefix("llw")
      else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(
        addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        == 0
      {
        let address = String(cString: host)
        if !address.hasPrefix("169.254.") { result.append((name, address)) }
      }
    }
    var seen = Set<String>()
    return result.sorted { $0.0 < $1.0 }.compactMap { name, address in
      seen.insert(address).inserted ? LocalAddress(interface: name, address: address) : nil
    }
  }
}

struct LocalAddress: Identifiable, Equatable, Sendable {
  let interface: String
  let address: String
  var id: String { address }
}
