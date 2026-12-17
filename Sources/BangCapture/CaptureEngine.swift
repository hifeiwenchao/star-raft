import CaptureCore
import Darwin
import Foundation

public enum EngineState: Equatable, Sendable {
  case stopped, starting, running, stopping
  case failed(String)
}

/// The only process this object signals is the Process it created.
@MainActor public final class CaptureEngine {
  public var onEvent: ((CaptureEvent) -> Void)?
  public var onState: ((EngineState) -> Void)?
  public var onUnexpectedExit: ((Int32) -> Void)?
  public private(set) var state: EngineState = .stopped { didSet { onState?(state) } }
  public private(set) var lastDiagnostic = ""
  private var process: Process?
  private var outputPipe: Pipe?
  private var errorPipe: Pipe?
  private var session = UUID()
  private var timeoutTask: Task<Void, Never>?
  private var finishedReaders = 0
  private var exitedProcess: Process?
  private var commandDirectory: URL?

  public init() {}

  public func start(port: Int, executable: String? = nil, confDirectory: URL, proxySettingsFile: URL? = nil, mqttMode: String? = nil) {
    guard process == nil else { return }
    session = UUID()
    let token = session
    lastDiagnostic = ""
    finishedReaders = 0
    exitedProcess = nil
    state = .starting
    guard (1...65535).contains(port) else {
      state = .failed("端口必须在 1–65535 之间")
      return
    }
    guard let path = Self.discoverExecutable(preferred: executable) else {
      state = .failed(Bundle.main.bundleURL.pathExtension == "app"
        ? "内置抓包引擎缺失或不可执行，请重新安装星舟。"
        : "未找到开发环境中的 mitmdump，请按 README 配置环境或选择自定义引擎。")
      return
    }
    do {
      let addon = addonPath()
      guard FileManager.default.fileExists(atPath: addon) else {
        throw RuntimeError.message("缺少抓包插件：\(addon)")
      }
      try FileManager.default.createDirectory(at: confDirectory, withIntermediateDirectories: true)
      let p = Process()
      let commands = confDirectory.appendingPathComponent("commands-" + UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      commandDirectory = commands
      p.executableURL = URL(fileURLWithPath: path)
      p.arguments = [
        "-q", "--set", "flow_detail=0", "--set", "termlog_verbosity=error", "--set",
        "connection_strategy=lazy", "-s", addon, "--listen-host", "0.0.0.0", "--listen-port",
        String(port), "--set", "confdir=\(confDirectory.path)",
      ]
      if let mqttMode { p.arguments?.append(contentsOf: ["--mode", "regular", "--mode", mqttMode]) }
      var environment = ProcessInfo.processInfo.environment
      environment["PYTHONUNBUFFERED"] = "1"
      // The signed app bundle must remain read-only while the addon is imported.
      environment["PYTHONDONTWRITEBYTECODE"] = "1"
      environment["STAR_RAFT_COMMAND_DIRECTORY"] = commands.path
      if let proxySettingsFile { environment["STAR_RAFT_PROXY_SETTINGS"] = proxySettingsFile.path }
      p.environment = environment
      let out = Pipe()
      let err = Pipe()
      outputPipe = out
      errorPipe = err
      p.standardOutput = out
      p.standardError = err
      p.standardInput = FileHandle.nullDevice
      // Reads and JSON decoding stay on serial background queues. Await each bounded
      // delivery to keep event ordering and prevent an unbounded UI task backlog.
      p.terminationHandler = { [weak self] child in
        Task { @MainActor [weak self] in self?.terminated(child, token: token) }
      }
      try p.run()
      process = p
      read(out.fileHandleForReading, token: token, diagnostics: false)
      read(err.fileHandleForReading, token: token, diagnostics: true)
      timeoutTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(12))
        guard !Task.isCancelled, let self, self.session == token, self.state == .starting else {
          return
        }
        self.state = .failed("代理启动超时。\(self.lastDiagnostic)")
        self.terminateOwnedProcess()
      }
    } catch {
      cleanup()
      state = .failed("启动代理失败：\(error.localizedDescription)")
    }
  }

  public func stop() {
    guard process != nil else {
      state = .stopped
      return
    }
    guard state != .stopping else { return }
    timeoutTask?.cancel()
    state = .stopping
    terminateOwnedProcess()
  }

  func sendSocketMessage(flowID: String, kind: String, data: Data) throws {
    guard state == .running, let commandDirectory, data.count <= SocketMessage.maximumBytes,
      ["text", "binary"].contains(kind) else { throw RuntimeError.message("无法向此连接发送消息") }
    let url = commandDirectory.appendingPathComponent("socket-" + UUID().uuidString + ".json")
    let command = ["flowID": flowID, "kind": kind, "payload": data.base64EncodedString()]
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    try encoder.encode(command).write(to: url, options: .atomic)
  }

  func resolveBreakpoint(id: String, command: Data) throws {
    guard state == .running, UUID(uuidString: id) != nil, let commandDirectory,
      command.count <= 4 * 1024 * 1024 else {
      throw RuntimeError.message("断点已结束或命令无效，请刷新挂起列表。")
    }
    let file = commandDirectory.appendingPathComponent(id + ".json")
    try command.write(to: file, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  }

  /// Synchronous application-exit cleanup; SIGKILL is restricted to our still-running PID.
  public func shutdown() {
    session = UUID()
    timeoutTask?.cancel()
    if let child = process, child.isRunning {
      child.terminate()
      if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
      child.waitUntilExit()
    }
    process = nil
    cleanup()
    state = .stopped
  }

  private func terminateOwnedProcess() {
    guard let child = process, child.isRunning else { return }
    child.terminate()
    let token = session
    Task { @MainActor [weak self, weak child] in
      try? await Task.sleep(for: .seconds(2))
      guard let self, self.session == token, let child, self.process === child, child.isRunning
      else { return }
      Darwin.kill(child.processIdentifier, SIGKILL)
    }
  }

  private nonisolated func read(_ handle: FileHandle, token: UUID, diagnostics: Bool) {
    DispatchQueue(label: "star-raft.pipe.\(diagnostics)").async { [weak self] in
      let descriptor = handle.fileDescriptor
      var bytes = [UInt8](repeating: 0, count: 65536)
      var decoder = EventStreamDecoder()
      while true {
        let count = Darwin.read(descriptor, &bytes, bytes.count)
        if count < 0, errno == EINTR { continue }
        if count <= 0 { break }
        let data = Data(bytes.prefix(count))
        var records: [CaptureStreamRecord] = []
        var failed = false
        if !diagnostics {
          do { records = try decoder.append(data) } catch { failed = true }
        }
        if !diagnostics, records.isEmpty, !failed { continue }
        let decodedRecords = records
        let decodingFailed = failed
        let delivered = DispatchSemaphore(value: 0)
        Task { @MainActor [weak self] in
          defer { delivered.signal() }
          guard let self, self.session == token else { return }
          if diagnostics {
            self.appendDiagnostic(data)
          } else if decodingFailed {
            self.protocolFailure()
          } else {
            self.consume(decodedRecords)
          }
        }
        delivered.wait()
        if decodingFailed { break }
      }
      Task { @MainActor [weak self] in
        guard let self, self.session == token else { return }
        self.finishedReaders += 1
        if let child = self.exitedProcess { self.finishTermination(child, token: token) }
      }
    }
  }

  private func appendDiagnostic(_ data: Data) {
    lastDiagnostic += String(decoding: data, as: UTF8.self)
    if lastDiagnostic.utf8.count > 65536 { lastDiagnostic = String(lastDiagnostic.suffix(16000)) }
  }

  private func consume(_ records: [CaptureStreamRecord]) {
    guard state == .starting || state == .running else { return }
    for record in records {
      guard state == .starting || state == .running else { return }
      guard case .event(let event) = record else {
        if case .diagnostic(let data) = record { appendDiagnostic(data) }
        continue
      }
      if event.type == "ready", state == .starting {
        timeoutTask?.cancel()
        state = .running
      }
      onEvent?(event)
    }
  }

  private func protocolFailure() {
    guard state == .starting || state == .running else { return }
    state = .failed("代理事件超过允许的大小")
    terminateOwnedProcess()
  }

  private func terminated(_ child: Process, token: UUID) {
    guard session == token, process === child else { return }
    exitedProcess = child
    finishTermination(child, token: token)
  }

  private func finishTermination(_ child: Process, token: UUID) {
    guard session == token, process === child, finishedReaders == 2 else { return }
    let previous = state
    process = nil
    exitedProcess = nil
    cleanup()
    switch previous {
    case .stopping: state = .stopped
    case .failed: break
    default:
      if previous == .running { onUnexpectedExit?(child.terminationStatus) }
      state = .failed("代理进程意外退出（\(child.terminationStatus)）。\(lastDiagnostic)")
    }
  }

  private func cleanup() {
    if let commandDirectory { try? FileManager.default.removeItem(at: commandDirectory) }
    commandDirectory = nil
    timeoutTask?.cancel()
    timeoutTask = nil
    // Closing our read ends unblocks worker reads. Queued deliveries carry session tokens.
    try? outputPipe?.fileHandleForReading.close()
    try? errorPipe?.fileHandleForReading.close()
    outputPipe = nil
    errorPipe = nil
  }

  public static func discoverExecutable(preferred: String? = nil, bundleURL: URL = Bundle.main.bundleURL) -> String? {
    let fm = FileManager.default
    func executableFile(_ path: String) -> Bool {
      var directory: ObjCBool = false
      return fm.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue && fm.isExecutableFile(atPath: path)
    }
    if let preferred, executableFile(preferred) { return preferred }
    if bundleURL.pathExtension == "app" {
      let bundled = bundleURL.appendingPathComponent("Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump").path
      return executableFile(bundled) ? bundled : nil
    }
    let env = ProcessInfo.processInfo.environment
    let home = fm.homeDirectoryForCurrentUser.path
    var paths = [env["STAR_RAFT_MITMDUMP"]].compactMap { $0 }
    paths += [
      "\(home)/miniconda3", "\(home)/anaconda3", "\(home)/miniforge3", "/opt/miniconda3",
      "/opt/anaconda3", "/opt/homebrew/Caskroom/miniconda/base",
    ].map { "\($0)/envs/star-raft/bin/mitmdump" }
    paths += (env["PATH"] ?? "").split(separator: ":").map { "\($0)/mitmdump" }
    return paths.first(where: executableFile)
  }

  private func addonPath() -> String {
    if let bundled = Bundle.main.url(
      forResource: "capture_addon", withExtension: "py", subdirectory: "engine")
    {
      return bundled.path
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(
      "engine/capture_addon.py"
    ).path
  }
}

private enum RuntimeError: LocalizedError {
  case message(String)
  var errorDescription: String? {
    if case .message(let text) = self { return text }
    return nil
  }
}
