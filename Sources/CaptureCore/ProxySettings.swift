import Foundation
import Darwin

public struct URLMappingRule: Codable, Identifiable, Equatable, Sendable {
  public var id: String
  public var enabled: Bool
  public var fromURL: String
  public var toURL: String
  public var preserveHost: Bool

  public init(id: String = UUID().uuidString, enabled: Bool = true, fromURL: String = "", toURL: String = "", preserveHost: Bool = false) {
    self.id = id
    self.enabled = enabled
    self.fromURL = fromURL
    self.toURL = toURL
    self.preserveHost = preserveHost
  }
}

public struct CaptureLocationRule: Codable, Identifiable, Equatable, Sendable {
  public var id: String
  public var enabled: Bool
  public var location: String

  public init(id: String = UUID().uuidString, enabled: Bool = true, location: String = "") {
    self.id = id
    self.enabled = enabled
    self.location = location
  }
}

public struct RuleConfiguration: Codable, Equatable, Sendable {
  public var mappingEnabled: Bool
  public var mappings: [URLMappingRule]
  public var includes: [CaptureLocationRule]
  public var excludes: [CaptureLocationRule]
  public var localMappings: [LocalMappingRule]
  public var breakpoints: [BreakpointRule]
  public var throttle: ThrottleSettings
  public var rewrites: [RewriteRule]

  public init(mappingEnabled: Bool = false, mappings: [URLMappingRule] = [], includes: [CaptureLocationRule] = [], excludes: [CaptureLocationRule] = [], localMappings: [LocalMappingRule] = [], breakpoints: [BreakpointRule] = [], throttle: ThrottleSettings = ThrottleSettings(), rewrites: [RewriteRule] = []) {
    self.mappingEnabled = mappingEnabled
    self.mappings = mappings
    self.includes = includes
    self.excludes = excludes
    self.localMappings = localMappings
    self.breakpoints = breakpoints
    self.throttle = throttle
    self.rewrites = rewrites
  }

  private enum CodingKeys: String, CodingKey {
    case mappingEnabled, mappings, includes, excludes, localMappings, breakpoints, throttle, rewrites
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    mappingEnabled = try c.decodeIfPresent(Bool.self, forKey: .mappingEnabled) ?? false
    mappings = try c.decodeIfPresent([URLMappingRule].self, forKey: .mappings) ?? []
    includes = try c.decodeIfPresent([CaptureLocationRule].self, forKey: .includes) ?? []
    excludes = try c.decodeIfPresent([CaptureLocationRule].self, forKey: .excludes) ?? []
    localMappings = try c.decodeIfPresent([LocalMappingRule].self, forKey: .localMappings) ?? []
    breakpoints = try c.decodeIfPresent([BreakpointRule].self, forKey: .breakpoints) ?? []
    rewrites = try c.decodeIfPresent([RewriteRule].self, forKey: .rewrites) ?? []
    throttle = try c.decodeIfPresent(ThrottleSettings.self, forKey: .throttle) ?? ThrottleSettings()
  }

  public func validate() throws {
    for (index, rule) in rewrites.enumerated() {
      let label = "第\(index + 1)条改写规则"
      try Self.validateLocation(rule.location, label: label)
      try rule.validate(label: label)
    }
    for (index, rule) in localMappings.enumerated() {
      let label = "第\(index + 1)条本地映射"
      try Self.validateURL(rule.fromURL, source: true, label: label + "的来源 URL")
      guard rule.filePath.hasPrefix("/"), !rule.filePath.contains("\0") else {
        try Self.fail(label, "请选择本机文件的绝对路径。")
      }
      guard (200...599).contains(rule.statusCode) else { try Self.fail(label, "状态码必须是 200 至 599。") }
      guard rule.contentType.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value < 127 }) else {
        try Self.fail(label, "Content-Type 不能包含控制字符或非 ASCII 字符。")
      }
    }
    for (index, rule) in breakpoints.enumerated() {
      try Self.validateLocation(rule.location, label: "第\(index + 1)条断点位置")
      guard rule.onRequest || rule.onResponse else { try Self.fail("第\(index + 1)条断点", "至少选择请求或响应阶段。") }
    }
    guard (0...60_000).contains(throttle.latencyMilliseconds),
      (0...1_073_741_824).contains(throttle.uploadBytesPerSecond),
      (0...1_073_741_824).contains(throttle.downloadBytesPerSecond) else {
      try Self.fail("弱网设置", "延迟须为 0 至 60000 ms，带宽须为 0 至 1048576 KB/s（0 表示不限速）。")
    }
    for (index, rule) in mappings.enumerated() {
      try Self.validateURL(rule.fromURL, source: true, label: "第\(index + 1)条映射的来源 URL")
      try Self.validateURL(rule.toURL, source: false, label: "第\(index + 1)条映射的目标 URL")
    }
    for (index, rule) in includes.enumerated() {
      try Self.validateLocation(rule.location, label: "第\(index + 1)条包含位置")
    }
    for (index, rule) in excludes.enumerated() {
      try Self.validateLocation(rule.location, label: "第\(index + 1)条排除位置")
    }
  }

  /// Returns an earlier enabled rule only when it covers every URL of this rule.
  /// New editor drafts are treated as appended; invalid drafts have no warning.
  public func shadowingMappingID(for rule: URLMappingRule) -> String? {
    guard mappingEnabled, rule.enabled,
      let source = MappingSource(rule.fromURL) else { return nil }
    let end = mappings.firstIndex(where: { $0.id == rule.id }) ?? mappings.endIndex
    return mappings[..<end].first {
      $0.enabled && MappingSource($0.fromURL)?.covers(source) == true
    }?.id
  }

  private struct MappingSource {
    let scheme: String
    let host: String
    let wildcardHost: Bool
    let port: Int
    let path: String
    let wildcardPath: Bool
    let query: String

    init?(_ value: String) {
      guard (try? RuleConfiguration.validateURL(value, source: true, label: "")) != nil,
        let parts = URLComponents(string: value), let scheme = parts.scheme?.lowercased(),
        var host = parts.host?.lowercased() else { return nil }
      while host.hasSuffix(".") { host.removeLast() }
      wildcardHost = host.hasPrefix("*.")
      self.host = wildcardHost ? String(host.dropFirst(2)) : host
      self.scheme = scheme
      port = parts.port ?? (scheme == "https" ? 443 : 80)
      let encodedPath = parts.percentEncodedPath
      wildcardPath = encodedPath.hasSuffix("*")
      path = wildcardPath ? String(encodedPath.dropLast()) : (encodedPath.isEmpty ? "/" : encodedPath)
      query = parts.percentEncodedQuery ?? ""
    }

    func covers(_ other: MappingSource) -> Bool {
      guard scheme == other.scheme, port == other.port,
        query.isEmpty || query == other.query else { return false }
      if wildcardHost {
        guard host == other.host || other.host.hasSuffix("." + host) else { return false }
      } else {
        guard !other.wildcardHost, host == other.host else { return false }
      }
      if wildcardPath { return other.path.hasPrefix(path) }
      return !other.wildcardPath && path == other.path
    }
  }

  private struct ValidationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  private static func fail(_ label: String, _ message: String) throws -> Never {
    throw ValidationError(message: label + "：" + message)
  }

  private static func validateURL(_ string: String, source: Bool, label: String) throws {
    guard string.unicodeScalars.allSatisfy(\.isASCII) else {
      try fail(label, "中文域名请使用 Punycode，中文路径和参数请先进行 URL 百分号编码。")
    }
    guard !string.isEmpty, !string.contains(where: { $0.isWhitespace }),
      let components = URLComponents(string: string),
      ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
      let host = components.host, !host.isEmpty
    else { try fail(label, "请输入完整的 HTTP 或 HTTPS 地址。") }
    guard components.user == nil, components.password == nil, components.fragment == nil else {
      try fail(label, "不能包含用户名、密码或片段。")
    }
    try validateHost(host, wildcard: source, label: label)
    try validateAuthorityPort(string, wildcard: false, label: label)
    try validatePath(components.percentEncodedPath, wildcard: source, label: label)
    guard components.percentEncodedQuery?.contains("*") != true else { try fail(label, "查询参数不支持通配符。") }
    if !source, string.contains("*") { try fail(label, "目标地址不支持通配符。") }
  }

  private static func validateLocation(_ string: String, label: String) throws {
    guard string.unicodeScalars.allSatisfy(\.isASCII) else {
      try fail(label, "中文域名请使用 Punycode，中文路径请先进行 URL 百分号编码。")
    }
    guard !string.isEmpty, !string.contains(where: { $0.isWhitespace }), !string.contains("?"), !string.contains("#"), !string.contains("@") else {
      try fail(label, "请输入域名或 HTTP(S) 位置，不要包含查询参数、片段或用户信息。")
    }
    let absolute = string.contains("://") ? string : "http://" + string
    // A wildcard port is valid for locations but URLComponents only accepts numeric ports.
    let authority = authority(of: absolute)
    let normalized: String
    if authority.hasSuffix(":*") {
      normalized = absolute.replacingOccurrences(of: authority, with: String(authority.dropLast(2)), range: absolute.range(of: authority))
    } else { normalized = absolute }
    guard let components = URLComponents(string: normalized),
      ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
      let host = components.host, !host.isEmpty,
      components.user == nil, components.password == nil, components.fragment == nil
    else { try fail(label, "请输入有效的域名、IP 或 HTTP(S) 位置。") }
    try validateHost(host, wildcard: true, label: label)
    try validateAuthorityPort(absolute, wildcard: true, label: label)
    try validatePath(components.percentEncodedPath, wildcard: true, label: label)
  }

  private static func validateHost(_ host: String, wildcard: Bool, label: String) throws {
    var name = host
    if wildcard, name.hasPrefix("*.") { name = String(name.dropFirst(2)) }
    guard !name.isEmpty, !name.contains("*"), !name.contains("%") else {
      try fail(label, "域名只支持完整域名或开头的 *. 通配符，不支持全局 *。")
    }
    if name.hasPrefix("["), name.hasSuffix("]") {
      var address = in6_addr()
      let valid = String(name.dropFirst().dropLast()).withCString { inet_pton(AF_INET6, $0, &address) == 1 }
      guard valid else { try fail(label, "IPv6 地址无效，请使用方括号包围地址。") }
      return
    }
    let labels = name.split(separator: ".", omittingEmptySubsequences: false)
    guard !name.contains(":"), name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" }),
      labels.enumerated().allSatisfy({ index, part in
        if part.isEmpty { return index == labels.count - 1 }
        return !part.hasPrefix("-") && !part.hasSuffix("-")
      }) else { try fail(label, "域名或 IP 地址格式无效。") }
  }

  private static func validatePath(_ path: String, wildcard: Bool, label: String) throws {
    let stars = path.filter { $0 == "*" }.count
    guard stars == 0 || (wildcard && stars == 1 && path.hasSuffix("*")) else {
      try fail(label, "路径只允许在末尾使用一个 * 通配符。")
    }
  }

  private static func authority(of string: String) -> String {
    guard let schemeEnd = string.range(of: "://")?.upperBound else { return "" }
    return String(string[schemeEnd...].prefix { !["/", "?", "#"].contains($0) })
  }

  private static func validateAuthorityPort(_ string: String, wildcard: Bool, label: String) throws {
    let authority = authority(of: string)
    let suffix: Substring
    if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
      suffix = authority[authority.index(after: close)...]
    } else if let colon = authority.firstIndex(of: ":") {
      suffix = authority[colon...]
    } else { return }
    guard !suffix.isEmpty else { return }
    guard suffix.first == ":" else { try fail(label, "端口格式无效。") }
    let port = String(suffix.dropFirst())
    if wildcard, port == "*" { return }
    guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(port), (1...65535).contains(number) else {
      try fail(label, "端口必须是 1 至 65535 的整数" + (wildcard ? "或 *。" : "。"))
    }
  }
}
