import Foundation

/// Saved only in the local script library. Match the original URL, before Map Remote.
public struct DecryptionRule: Identifiable, Codable, Equatable, Sendable {
  public var id: UUID
  public var enabled: Bool
  public var location: String
  public var language: String
  public var script: String

  public static let pythonTemplate = """
  from Crypto.Cipher import AES, DES

  def decrypt(body, context):
      # body 是原始响应字节，在这里调用此站点的解密方法。
      raise NotImplementedError("请填写此站点的解密方法")
  """

  public static let javascriptTemplate = """
  function decrypt(body, context) {
    // body 是 Uint8Array。context.bodyText、context.bodyBase64 和 CryptoJS 可直接使用。
    throw new Error("请填写此站点的解密方法");
  }
  """

  public init(id: UUID = UUID(), enabled: Bool = true, location: String = "",
    language: String = "python", script: String? = nil) {
    self.id = id
    self.enabled = enabled
    self.location = location
    self.language = language
    self.script = script ?? (language == "javascript" ? Self.javascriptTemplate : Self.pythonTemplate)
  }

  public static func suggestedLocation(for url: String) -> String {
    guard var components = URLComponents(string: url), components.host != nil else { return "" }
    components.user = nil
    components.password = nil
    components.fragment = nil
    components.query = nil
    return components.string ?? ""
  }
}

public struct DecryptionLocation: Sendable {
  private let host: String
  private let scheme: String?
  private let port: Int?
  private let path: String
  private let descendants: Bool

  public init(_ location: String) throws {
    let absolute = location.contains("://")
    let value = absolute ? location : "https://" + location
    guard let c = URLComponents(string: value), let parsedHost = c.host, !parsedHost.isEmpty,
      ["https", "http"].contains(c.scheme?.lowercased() ?? ""),
      !location.contains(where: { $0.isWhitespace }), !location.contains("\\"),
      c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
      !parsedHost.contains("*"), !parsedHost.contains("%"),
      c.port.map({ (1...65535).contains($0) }) != false else {
      throw RuleError("请输入域名或 HTTP(S) 地址，可在路径末尾使用 /*。")
    }
    // Foundation returns nil for an invalid or empty port; distinguish it from an omitted one.
    let authority = value.dropFirst((c.scheme?.count ?? 0) + 3)
      .prefix { $0 != "/" }
    guard !authority.hasSuffix(":"), !authority.contains("%"),
          c.port != nil || authority.hasSuffix("]") || !authority.contains(":") else {
      throw RuleError("域名或端口无效。")
    }
    let rawPath = c.percentEncodedPath
    descendants = rawPath.isEmpty || rawPath.hasSuffix("/*")
    path = rawPath.hasSuffix("/*") ? String(rawPath.dropLast()) : rawPath
    guard !path.contains("*") else { throw RuleError("仅支持目录末尾的 /* 通配符。") }
    host = parsedHost.lowercased()
    scheme = absolute ? c.scheme?.lowercased() : nil
    port = c.port ?? scheme.map { $0 == "https" ? 443 : 80 }
  }

  public func matches(_ url: URLComponents) -> Bool {
    guard let candidate = url.scheme?.lowercased(), ["http", "https"].contains(candidate),
      scheme == nil || scheme == candidate, url.host?.lowercased() == host,
      port == nil || port == (url.port ?? (candidate == "https" ? 443 : 80)) else { return false }
    let actualPath = url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath
    return descendants ? actualPath.hasPrefix(path) : actualPath == path
  }
}

public struct DecryptionRuleFile {
  private static let maxFileBytes = 2 * 1024 * 1024
  private let file: URL

  public init(directory: URL) {
    file = directory.appendingPathComponent("response-decryption.json")
  }

  public func read() throws -> [DecryptionRule] {
    let handle: FileHandle
    do { handle = try FileHandle(forReadingFrom: file) }
    catch let e as CocoaError where e.code == .fileNoSuchFile || e.code == .fileReadNoSuchFile { return [] }
    defer { try? handle.close() }
    let data = try handle.read(upToCount: Self.maxFileBytes + 1) ?? Data()
    guard data.count <= Self.maxFileBytes else { throw RuleError("解密规则文件超过 2 MiB。") }
    let rules = try JSONDecoder().decode([DecryptionRule].self, from: data)
    try Self.validate(rules)
    return rules
  }

  public static func validate(_ rules: [DecryptionRule]) throws {
    guard rules.count <= 128, Set(rules.map(\.id)).count == rules.count else {
      throw RuleError("最多保存 128 条解密规则，每条规则需要独立 ID。")
    }
    for rule in rules {
      guard ["python", "javascript"].contains(rule.language) else { throw RuleError("脚本语言无效。") }
      _ = try DecryptionLocation(rule.location)
      guard !rule.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        rule.script.utf8.count <= 65536 else { throw RuleError("解密脚本不能为空，最大为 64 KiB。") }
    }
  }

  public func save(_ rules: [DecryptionRule]) throws {
    try Self.validate(rules)
    let data = try JSONEncoder().encode(rules)
    guard data.count <= Self.maxFileBytes else { throw RuleError("解密规则文件超过 2 MiB。") }
    let directory = file.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    // The script may contain keys. Create the temp file privately before writing any bytes.
    let staging = directory.appendingPathComponent(".decrypt-" + UUID().uuidString)
    let descriptor = open(staging.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { try? FileManager.default.removeItem(at: staging) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try handle.write(contentsOf: data)
    try handle.synchronize()
    try handle.close()
    guard rename(staging.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  }
}
