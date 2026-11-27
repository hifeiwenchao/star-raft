import Foundation
import Network
import Security
import SwiftUI

@MainActor
final class CaptureDiagnostics: ObservableObject {
  @Published private(set) var checking = false
  @Published private(set) var certificateStatus = "尚未检查"
  @Published private(set) var trustStatus = "尚未检查"
  @Published private(set) var connectionStatus = "尚未检查"
  @Published private(set) var proxyStatus = "尚未检查"

  func check(port: Int, certificateURL: URL, engineRunning: Bool) async {
    guard !checking else { return }
    checking = true
    defer { checking = false }
    let certificate = await Task.detached(priority: .utility) {
      Self.certificateResult(at: certificateURL)
    }.value
    guard !Task.isCancelled else { return }
    certificateStatus = certificate.exists ? "已生成本机 CA" : "尚未生成：先开始抓包，再安装证书"
    trustStatus = certificate.message
    let reachable = await LocalProxyProbe.check(port: port)
    guard !Task.isCancelled else { return }
    connectionStatus = reachable ? "本机代理端口可连接（127.0.0.1:\(port)）"
      : engineRunning ? "代理端口无法连接，请停止后重新开始抓包" : "代理未启动，请先开始抓包"
    let reader = SystemProxyManager(backupURL: certificateURL.deletingLastPathComponent().appendingPathComponent("system-proxy-backup.plist"))
    do { proxyStatus = try await reader.status(port: port) ?? "已启用的网络服务均接入星舟" }
    catch { proxyStatus = "无法检查系统代理：\(error.localizedDescription)" }
  }

  nonisolated static func certificateResult(at url: URL) -> (exists: Bool, message: String) {
    guard FileManager.default.fileExists(atPath: url.path) else { return (false, "尚无证书，无法检查信任状态") }
    guard let handle = try? FileHandle(forReadingFrom: url) else {
      return (true, "证书无法读取，请检查 CA 文件")
    }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: 1024 * 1024 + 1), data.count <= 1024 * 1024,
      let certificate = decodeCertificate(data) else { return (true, "证书无法读取或格式无效，请检查 CA 文件") }
    var trust: SecTrust?
    // Match the HTTPS use case so a certificate trusted only for SSL is accepted.
    guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, nil), &trust) == errSecSuccess,
      let trust else { return (true, "无法检查信任状态，请在钥匙串访问中确认") }
    SecTrustSetNetworkFetchAllowed(trust, false)
    var error: CFError?
    let trusted = SecTrustEvaluateWithError(trust, &error)
    return (true, trusted ? "系统已信任当前 CA" : "尚未通过 HTTPS 信任检查：请按证书说明安装并设为始终信任")
  }

  nonisolated static func decodeCertificate(_ data: Data) -> SecCertificate? {
    if let certificate = SecCertificateCreateWithData(nil, data as CFData) { return certificate }
    guard let text = String(data: data, encoding: .utf8),
      let begin = text.range(of: "-----BEGIN CERTIFICATE-----"),
      let end = text.range(of: "-----END CERTIFICATE-----", range: begin.upperBound..<text.endIndex),
      let decoded = Data(base64Encoded: String(text[begin.upperBound..<end.lowerBound]), options: .ignoreUnknownCharacters)
    else { return nil }
    return SecCertificateCreateWithData(nil, decoded as CFData)
  }
}

/// A bounded TCP-only check; no HTTP request or user credentials are transmitted.
private final class LocalProxyProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Bool, Never>?
  private let connection: NWConnection
  private let queue = DispatchQueue(label: "StarRaft.proxy-check")
  private init(port: NWEndpoint.Port) { connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp) }
  static func check(port: Int) async -> Bool {
    guard let port = UInt16(exactly: port), port != 0, let endpoint = NWEndpoint.Port(rawValue: port) else { return false }
    let probe = LocalProxyProbe(port: endpoint)
    return await withCheckedContinuation { continuation in probe.start(continuation) }
  }
  private func start(_ continuation: CheckedContinuation<Bool, Never>) {
    self.continuation = continuation
    connection.stateUpdateHandler = { [self] state in
      switch state {
      case .ready: finish(true)
      case .failed, .cancelled: finish(false)
      default: break
      }
    }
    queue.asyncAfter(deadline: .now() + 2) { [self] in finish(false) }
    connection.start(queue: queue)
  }
  private func finish(_ result: Bool) {
    lock.lock()
    let pending = continuation
    continuation = nil
    lock.unlock()
    guard let pending else { return }
    connection.stateUpdateHandler = nil
    connection.cancel()
    pending.resume(returning: result)
  }
}
