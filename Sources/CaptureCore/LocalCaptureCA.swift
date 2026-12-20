import CryptoKit
import Darwin
import Foundation
import Security

/// Only the public CA generated in StarRaft's engine directory is eligible for installation.
public struct LocalCaptureCA: Equatable, Sendable {
  public enum Failure: LocalizedError, Equatable {
    case missing, invalid, expired, changed, noLoginKeychain, existingPolicy, checkFailed
    case busy, authorization, untrusted, timeout

    public var errorDescription: String? {
      switch self {
      case .missing: return "尚未生成本机 CA。请先开始抓包，再重新检查。"
      case .invalid: return "本机 CA 文件无效或无法读取。请检查星舟的证书文件。"
      case .expired: return "本机 CA 不在有效期内。请检查系统时间和证书有效期。"
      case .changed: return "本机 CA 已更改或两个证书文件不一致。请重新检查并核对指纹。"
      case .noLoginKeychain: return "找不到可用的登录钥匙串（-25294）。请检查当前账户的登录钥匙串，再重新检查。"
      case .existingPolicy: return "此证书已有自定义信任设置。星舟不会覆盖，请按指纹核对现有设置或联系管理员。"
      case .checkFailed: return "无法读取证书信任状态。请确认已登录并解锁钥匙串。"
      case .busy: return "已有证书安装正在进行，请等待系统授权完成后重新检查。"
      case .authorization: return "安装未完成。请确认登录钥匙串已解锁，并在 macOS 授权窗口完成验证。"
      case .untrusted: return "系统尚未信任当前 CA。请重新检查，或向管理员确认信任策略。"
      case .timeout: return "系统未及时响应。请重新检查当前信任状态，再决定是否重试。"
      }
    }
  }

  private static let installation = NSLock()
  private let der: Data
  public var fingerprint: String {
    SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
  }

  public static func read(from directory: URL) throws -> Self {
    let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard folder >= 0 else { throw errno == ENOENT ? Failure.missing : Failure.invalid }
    defer { close(folder) }
    var info = stat()
    guard fstat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
      throw Failure.invalid
    }
    let data = try readCertificate("mitmproxy-ca-cert.cer", in: folder)
    guard try readCertificate("mitmproxy-ca-cert.pem", in: folder) == data else { throw Failure.changed }
    return Self(der: data)
  }

  private static func readCertificate(_ name: String, in folder: Int32) throws -> Data {
    let limit = 64 * 1024
    // Never follow a link to a different file or block on a pipe.
    let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw errno == ENOENT ? Failure.missing : Failure.invalid }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
      info.st_uid == getuid(), info.st_mode & 0o022 == 0, (1...limit).contains(Int(info.st_size)),
      let bytes = try? file.read(upToCount: limit + 1), bytes.count == info.st_size else { throw Failure.invalid }
    let data: Data
    if let text = String(data: bytes, encoding: .ascii) {
      let lines = text.split(whereSeparator: \.isNewline)
      guard lines.first == "-----BEGIN CERTIFICATE-----", lines.last == "-----END CERTIFICATE-----",
        let decoded = Data(base64Encoded: lines.dropFirst().dropLast().joined()) else { throw Failure.invalid }
      data = decoded
    } else {
      data = bytes
    }
    guard hasSingleDERSequence(data),
      let certificate = SecCertificateCreateWithData(nil, data as CFData),
      SecCertificateCopyData(certificate) as Data == data else { throw Failure.invalid }
    var commonName: CFString?
    guard SecCertificateCopyCommonName(certificate, &commonName) == errSecSuccess, commonName as String? == "mitmproxy",
      let subject = SecCertificateCopyNormalizedSubjectSequence(certificate),
      subject == SecCertificateCopyNormalizedIssuerSequence(certificate) else { throw Failure.invalid }
    let keys = [kSecOIDKeyUsage, kSecOIDBasicConstraints, kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter]
    let fields = SecCertificateCopyValues(certificate, keys as CFArray, nil) as? [String: [String: Any]]
    func value(_ key: CFString) -> Any? { fields?[key as String]?[kSecPropertyKeyValue as String] }
    guard let usage = value(kSecOIDKeyUsage) as? NSNumber,
      SecKeyUsage(rawValue: usage.uint32Value).contains(.keyCertSign),
      value(kSecOIDBasicConstraints) != nil,
      let start = value(kSecOIDX509V1ValidityNotBefore) as? NSNumber,
      let end = value(kSecOIDX509V1ValidityNotAfter) as? NSNumber else { throw Failure.invalid }
    let now = Date.timeIntervalSinceReferenceDate
    guard start.doubleValue <= now, now <= end.doubleValue else { throw Failure.expired }
    return data
  }

  // Security.framework may preserve or trim trailing data depending on the macOS version.
  // Check the outer SEQUENCE length before parsing. With a 64 KiB input limit, a canonical
  // DER length fits in at most two octets following the length marker.
  private static func hasSingleDERSequence(_ data: Data) -> Bool {
    guard data.first == 0x30, let marker = data.dropFirst().first else { return false }
    if marker < 0x80 { return data.count == 2 + Int(marker) }
    let count = Int(marker & 0x7f)
    let lengthBytes = data.dropFirst(2).prefix(count)
    guard (1...2).contains(count), lengthBytes.count == count, lengthBytes.first != 0 else { return false }
    let length = lengthBytes.reduce(0) { ($0 << 8) | Int($1) }
    return length >= 128 && data.count == 2 + count + length
  }

  /// Network fetches are disabled. A diagnostic check never opens Keychain Access or requests authorization.
  public func isTrustedForHTTPS() throws -> Bool {
    guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw Failure.invalid }
    var trust: SecTrust?
    guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, nil), &trust) == errSecSuccess,
      let trust, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { throw Failure.checkFailed }
    return SecTrustEvaluateWithError(trust, nil)
  }

  /// Called only in response to explicit confirmation of the displayed SHA-256 fingerprint.
  public func installForCurrentUser(from directory: URL) throws {
    try install(from: directory, trusted: isTrustedForHTTPS, checkPolicy: {
      guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw Failure.invalid }
      // add-trusted-cert replaces existing settings. Preserve custom restrictions and explicit denials.
      for domain: SecTrustSettingsDomain in [.user, .admin] {
        var settings: CFArray?
        switch SecTrustSettingsCopyTrustSettings(certificate, domain, &settings) {
        case errSecItemNotFound, errSecNoTrustSettings: break
        case errSecSuccess: throw Failure.existingPolicy
        default: throw Failure.checkFailed
        }
      }
    }, security: Self.runSecurity)
  }

  func install(from directory: URL, trusted: () throws -> Bool, checkPolicy: () throws -> Void,
               security: ([String]) throws -> String) throws {
    // A second window must not be able to queue another authorization prompt.
    guard Self.installation.try() else { throw Failure.busy }
    defer { Self.installation.unlock() }
    guard try Self.read(from: directory) == self else { throw Failure.changed }
    if try trusted() { return }
    let output = try security(["login-keychain"]).trimmingCharacters(in: .whitespacesAndNewlines)
    guard output.hasPrefix("\"/"), output.hasSuffix("\""), !output.contains("\n") else {
      throw Failure.noLoginKeychain
    }
    let login = String(output.dropFirst().dropLast())
    var info = stat()
    guard lstat(login, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
      info.st_uid == getuid(), FileManager.default.isWritableFile(atPath: login) else {
      throw Failure.noLoginKeychain
    }
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: stage) }
    // Pass the exact, single DER object the user reviewed, never a mutable input or a CA private key.
    let snapshot = stage.appendingPathComponent("mitmproxy-ca-cert.cer")
    try der.write(to: snapshot, options: .withoutOverwriting)
    try validateRoot(in: stage)
    try checkPolicy()
    guard try Self.read(from: directory) == self else { throw Failure.changed }
    _ = try security(["add-trusted-cert", "-r", "trustRoot", "-p", "ssl", "-k", login, snapshot.path])
    guard try Self.read(from: directory) == self else { throw Failure.changed }
    guard try trusted() else { throw Failure.untrusted }
  }

  // Validate the CA flag, SSL server purpose and self-signature before changing trust.
  // Use only the public bytes already reviewed, with no system trust changes during verification.
  private func validateRoot(in stage: URL) throws {
    let pem = stage.appendingPathComponent("root.pem")
    let body = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
    try Data("-----BEGIN CERTIFICATE-----\n\(body)\n-----END CERTIFICATE-----\n".utf8)
      .write(to: pem, options: .withoutOverwriting)
    let purposes = try Self.run("/usr/bin/openssl", ["x509", "-in", pem.path, "-noout", "-purpose"], timeout: 10)
    guard purposes.split(whereSeparator: \.isNewline).contains("SSL server CA : Yes") else { throw Failure.invalid }
    _ = try Self.run("/usr/bin/openssl", ["verify", "-check_ss_sig", "-CAfile", pem.path, pem.path], timeout: 10)
  }

  private static func runSecurity(_ arguments: [String]) throws -> String {
    try run("/usr/bin/security", arguments, timeout: arguments.first == "login-keychain" ? 10 : 180)
  }

  private static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
    process.standardInput = FileHandle.nullDevice
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    try process.run()
    // These fixed commands emit only a path, a short list of purposes, or an error.
    guard finished.wait(timeout: .now() + timeout) == .success else {
      if process.isRunning { process.terminate() }
      if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
        // Only the fixed command launched above, never Keychain Access or a system service.
        kill(process.processIdentifier, SIGKILL)
        _ = finished.wait(timeout: .now() + 1)
      }
      throw Failure.timeout
    }
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
      if executable == "/usr/bin/openssl" { throw Failure.invalid }
      if arguments.first == "login-keychain" || text.contains("-25294") || text.contains("could not be found") {
        throw Failure.noLoginKeychain
      }
      throw Failure.authorization
    }
    return text
  }
}
