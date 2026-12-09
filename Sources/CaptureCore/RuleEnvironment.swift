import Foundation

/// The engine reads the active configuration at the root. All environments
/// therefore change together in the same atomic write as the engine settings.
@dynamicMemberLookup
public struct ProxySettings: Codable, Equatable, Sendable {
  private var active: RuleConfiguration
  public private(set) var environmentName: String
  private var otherEnvironments: [String: RuleConfiguration]

  public init(mappingEnabled: Bool = false, mappings: [URLMappingRule] = [],
              includes: [CaptureLocationRule] = [], excludes: [CaptureLocationRule] = [],
              localMappings: [LocalMappingRule] = [], breakpoints: [BreakpointRule] = [],
              throttle: ThrottleSettings = ThrottleSettings(), rewrites: [RewriteRule] = []) {
    active = RuleConfiguration(mappingEnabled: mappingEnabled, mappings: mappings,
      includes: includes, excludes: excludes, localMappings: localMappings,
      breakpoints: breakpoints, throttle: throttle, rewrites: rewrites)
    environmentName = "默认"
    otherEnvironments = [:]
  }

  public subscript<T>(dynamicMember key: WritableKeyPath<RuleConfiguration, T>) -> T {
    get { active[keyPath: key] }
    set { active[keyPath: key] = newValue }
  }

  public func shadowingMappingID(for rule: URLMappingRule) -> String? {
    active.shadowingMappingID(for: rule)
  }

  private enum Keys: String, CodingKey { case environmentName, otherEnvironments }

  public init(from decoder: Decoder) throws {
    active = try RuleConfiguration(from: decoder)
    let container = try decoder.container(keyedBy: Keys.self)
    environmentName = try container.decodeIfPresent(String.self, forKey: .environmentName) ?? "默认"
    otherEnvironments = try container.decodeIfPresent([String: RuleConfiguration].self, forKey: .otherEnvironments) ?? [:]
  }

  public func encode(to encoder: Encoder) throws {
    try active.encode(to: encoder)
    var container = encoder.container(keyedBy: Keys.self)
    try container.encode(environmentName, forKey: .environmentName)
    try container.encode(otherEnvironments, forKey: .otherEnvironments)
  }

  public var environmentNames: [String] {
    (Array(otherEnvironments.keys) + [environmentName]).sorted()
  }

  public func validate() throws {
    try Self.checkName(environmentName)
    guard otherEnvironments[environmentName] == nil else {
      throw RuleError("配置中包含同名环境。")
    }
    try active.validate()
    for (name, rules) in otherEnvironments {
      try Self.checkName(name)
      do { try rules.validate() } catch { throw RuleError("环境「\(name)」的规则无效。\(error.localizedDescription)") }
    }
  }

  private static func checkName(_ name: String) throws {
    guard !name.isEmpty, name.count <= 64,
      name == name.trimmingCharacters(in: .whitespacesAndNewlines),
      name.rangeOfCharacter(from: .controlCharacters) == nil else {
      throw RuleError("请输入 1 至 64 个字符的环境名称。")
    }
  }

  private func checkNewName(_ name: String) throws {
    try Self.checkName(name)
    guard !environmentNames.contains(name) else { throw RuleError("环境名称已存在。") }
  }

  public mutating func createEnvironment(_ name: String, copyingCurrent: Bool) throws {
    try checkNewName(name)
    otherEnvironments[environmentName] = active
    if !copyingCurrent { active = RuleConfiguration() }
    environmentName = name
  }

  public mutating func selectEnvironment(_ name: String) {
    guard let selected = otherEnvironments.removeValue(forKey: name) else { return }
    otherEnvironments[environmentName] = active
    environmentName = name
    active = selected
  }

  public mutating func renameEnvironment(_ name: String) throws {
    guard name != environmentName else { return }
    try checkNewName(name)
    environmentName = name
  }

  public mutating func deleteCurrentEnvironment() {
    guard let next = otherEnvironments.keys.sorted().first,
      let selected = otherEnvironments.removeValue(forKey: next) else { return }
    environmentName = next
    active = selected
  }
}

struct RuleError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}
