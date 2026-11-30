import CaptureCore
import Foundation

enum ReplayClient {
  /// curl verifies the current local CA; replay goes through the same proxy and
  /// rules as a device request. Never invokes a shell or follows redirects.
  static func send(_ draft: RequestDraft, port: Int, certificate: URL) async throws -> String {
    try draft.validate()
    let operation = ReplayProcess()
    let worker = Task.detached(priority: .utility) {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent("starraft-replay-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: directory) }
      let errorURL = directory.appendingPathComponent("stderr")
      let outputURL = directory.appendingPathComponent("status")
      FileManager.default.createFile(atPath: errorURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
      FileManager.default.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
      let errors = try FileHandle(forWritingTo: errorURL)
      let output = try FileHandle(forWritingTo: outputURL)
      defer { try? errors.close(); try? output.close() }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
      var arguments = ["--disable", "--silent", "--show-error", "--globoff", "--compressed", "--http1.1",
        "--max-time", "300", "--connect-timeout", "10", "--noproxy", "",
        "--proxy", "http://127.0.0.1:\(port)", "--cacert", certificate.path,
        "--output", "/dev/null", "--write-out", "%{http_code}", "--request", draft.method]
      if draft.method.uppercased() == "HEAD" { arguments += ["--head"] }
      for header in draft.headers where !["content-length", "transfer-encoding", "proxy-authorization", "proxy-connection", "accept-encoding"].contains(header.name.lowercased()) {
        arguments += ["--header", header.value.isEmpty ? header.name + ";" : header.name + ": " + header.value]
      }
      if draft.method.uppercased() != "HEAD", let encoded = draft.bodyBase64, let data = Data(base64Encoded: encoded) {
        let bodyURL = directory.appendingPathComponent("body")
        try data.write(to: bodyURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bodyURL.path)
        arguments += ["--data-binary", "@" + bodyURL.path]
      }
      arguments += ["--url", draft.url]
      process.arguments = arguments
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = output
      process.standardError = errors
      try Task.checkCancellation()
      try operation.run(process)
      process.waitUntilExit()
      try Task.checkCancellation()
      guard process.terminationStatus == 0 else {
        let handle = try FileHandle(forReadingFrom: errorURL)
        defer { try? handle.close() }
        let message = String(decoding: try handle.read(upToCount: 4096) ?? Data(), as: UTF8.self)
        throw NSError(domain: "StarRaft.Replay", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: message.isEmpty ? "请求发送失败。" : message])
      }
      return String(decoding: try Data(contentsOf: outputURL), as: UTF8.self)
    }
    return try await withTaskCancellationHandler { try await worker.value } onCancel: {
      worker.cancel()
      operation.cancel()
    }
  }
}

private final class ReplayProcess: @unchecked Sendable {
  private let lock = NSLock()
  private var process: Process?
  private var canceled = false
  func run(_ process: Process) throws {
    lock.lock(); defer { lock.unlock() }
    guard !canceled else { throw CancellationError() }
    self.process = process
    try process.run()
  }
  func cancel() {
    lock.lock(); defer { lock.unlock() }
    canceled = true
    if let process, process.isRunning { process.terminate() }
  }
}
