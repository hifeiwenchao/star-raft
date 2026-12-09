import CaptureCore
import Darwin
import Foundation

enum PythonDecryption {
  private struct Request: Encodable {
    let script: String
    let body: Data
    let url: String
    let method: String
    let requestHeaders: [Header]
    let responseHeaders: [Header]
  }

  private struct Reply: Decodable {
    let text: String?
    let error: String?
  }

  static func run(script: String, flow: CaptureFlow, language: String = "python") async throws -> String {
    let worker = Task.detached(priority: .userInitiated) {
      try Task.checkCancellation()
      guard let response = ResponseMockTemplate.captured(from: flow) else {
        throw DecryptionFailure("解密需要已完整保留的 HTTP 响应正文。")
      }
      let input = try JSONEncoder().encode(Request(script: script, body: response.data, url: flow.url,
        method: flow.method, requestHeaders: flow.requestHeaders, responseHeaders: flow.responseHeaders))
      guard input.count <= 4 * 1024 * 1024 else { throw DecryptionFailure("解密输入超过 4 MiB。") }
      let (url, arguments) = try helper(language: language)
      let output = try DecryptionProcess.execute(url: url, arguments: arguments, input: input)
      guard let reply = try? JSONDecoder().decode(Reply.self, from: output) else {
        throw DecryptionFailure("解密进程返回了无法识别的数据。")
      }
      if let message = reply.error { throw DecryptionFailure(String(message.prefix(2048))) }
      guard let text = reply.text else { throw DecryptionFailure("解密进程未返回明文。") }
      return text
    }
    return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
  }


  private static func helper(language: String) throws -> (URL, [String]) {
    let python: Bool
    switch language.lowercased() {
    case "javascript", "js": python = false
    case "python": python = true
    default: throw DecryptionFailure("不支持这种解密脚本语言。")
    }
    let fm = FileManager.default
    if Bundle.main.bundleURL.pathExtension == "app" {
      let path = python ? "Contents/Helpers/ResponseDecryptPython.app/Contents/MacOS/ResponseDecryptPython"
                        : "Contents/MacOS/star-raft-js"
      let url = Bundle.main.bundleURL.appendingPathComponent(path)
      guard fm.isExecutableFile(atPath: url.path) else { throw DecryptionFailure("应用内缺少解密组件，请重新安装星舟。") }
      return (url, [])
    }
    if !python {
      let url = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("StarRaftJS")
      guard let url, fm.isExecutableFile(atPath: url.path) else {
        throw DecryptionFailure("缺少开发版解密组件，请运行 swift build --product StarRaftJS。")
      }
      return (url, [])
    }
    let script = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("engine/decrypt_worker.py")
    let home = fm.homeDirectoryForCurrentUser.path
    let env = ProcessInfo.processInfo.environment
    let known = ["\(home)/miniconda3", "\(home)/miniforge3", "\(home)/anaconda3", "/opt/miniconda3",
                 "/opt/homebrew/Caskroom/miniconda/base"].map { $0 + "/envs/star-raft/bin/python" }
    let active = env["CONDA_DEFAULT_ENV"] == "star-raft" ? env["CONDA_PREFIX"].map { $0 + "/bin/python" } : nil
    guard fm.isReadableFile(atPath: script.path),
          let executable = ([active].compactMap { $0 } + known).first(where: fm.isExecutableFile) else {
      throw DecryptionFailure("请在项目根目录启动，并配置 star-raft Conda 环境。")
    }
    return (URL(fileURLWithPath: executable), ["-I", "-B", script.path])
  }
}

private struct DecryptionFailure: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

/// A single worker owns both pipes and its child PID. poll lets it drain output while writing
/// large ciphertexts, detect cancellation and enforce limits even when the script never returns.
enum DecryptionProcess {
  static func execute(url: URL, arguments: [String], input: Data, timeout: TimeInterval = 10,
                      maximumOutput: Int = 8 * 1024 * 1024) throws -> Data {
    let child = Process()
    let stdin = Pipe(), stdout = Pipe()
    child.executableURL = url
    child.arguments = arguments
    child.environment = [
      "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8",
      "TMPDIR": FileManager.default.temporaryDirectory.path
    ]
    child.standardInput = stdin
    child.standardOutput = stdout
    child.standardError = FileHandle.nullDevice
    let inputFile = stdin.fileHandleForWriting
    let outputFile = stdout.fileHandleForReading
    let writeFD = inputFile.fileDescriptor
    let readFD = outputFile.fileDescriptor
    for fd in [writeFD, readFD] {
      guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) != -1 else { throw POSIXError(.EIO) }
    }
    guard fcntl(writeFD, F_SETNOSIGPIPE, 1) != -1 else { throw POSIXError(.EIO) }
    try child.run()
    defer {
      if child.isRunning {
        let pid = child.processIdentifier
        // Foundation gives children a separate process group on macOS.
        Darwin.kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
      }
      child.waitUntilExit()
      try? inputFile.close()
      try? outputFile.close()
    }

    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(timeout))
    var written = 0
    var writing = true
    var reading = true
    var output = Data()
    var buffer = [UInt8](repeating: 0, count: 16384)
    while reading || child.isRunning {
      try Task.checkCancellation()
      guard clock.now < deadline else { throw DecryptionFailure("解密超时，已结束本次运行。") }
      if writing, written == input.count {
        try inputFile.close()
        writing = false
      }
      var descriptors = [
        pollfd(fd: reading ? readFD : -1, events: Int16(POLLIN), revents: 0),
        pollfd(fd: writing ? writeFD : -1, events: Int16(POLLOUT), revents: 0)
      ]
      let ready = poll(&descriptors, 2, 25)
      if ready < 0 {
        if errno == EINTR { continue }
        throw POSIXError(.EIO)
      }
      if descriptors[0].revents != 0 {
        let count = Darwin.read(readFD, &buffer, buffer.count)
        if count == 0 { reading = false }
        else if count > 0 {
          guard count <= maximumOutput - output.count else { throw DecryptionFailure("解密结果超出显示上限。") }
          output.append(buffer, count: count)
        } else if errno != EAGAIN && errno != EINTR { throw POSIXError(.EIO) }
      }
      if descriptors[1].revents != 0 {
        let count = input.withUnsafeBytes { bytes in
          Darwin.write(writeFD, bytes.baseAddress!.advanced(by: written), min(16384, input.count - written))
        }
        if count > 0 { written += count }
        else if count < 0, errno == EPIPE {
          try inputFile.close()
          writing = false
        } else if count < 0, errno != EAGAIN && errno != EINTR { throw POSIXError(.EIO) }
      }
    }
    guard child.terminationStatus == 0 || !output.isEmpty else { throw DecryptionFailure("解密进程异常退出。") }
    return output
  }
}
