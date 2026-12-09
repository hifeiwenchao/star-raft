import Foundation

public struct RewriteRule: Identifiable, Codable, Equatable, Sendable {
  public enum Stage: String, Codable, CaseIterable, Sendable { case request, response }
  public enum Target: String, Codable, CaseIterable, Sendable { case header, query, json }
  public enum Action: String, Codable, CaseIterable, Sendable { case set, remove }

  public var id: String
  public var enabled: Bool
  public var location: String
  public var stage: Stage
  public var target: Target
  public var action: Action
  public var key: String
  public var value: String

  public init(id: String = UUID().uuidString, enabled: Bool = true, location: String = "",
              stage: Stage = .request, target: Target = .header, action: Action = .set,
              key: String = "", value: String = "") {
    self.id = id
    self.enabled = enabled
    self.location = location
    self.stage = stage
    self.target = target
    self.action = action
    self.key = key
    self.value = value
  }

  func validate(label: String) throws {
    guard !key.isEmpty else { throw RuleError(label + "需要填写字段名称。") }
    switch target {
    case .header:
      let tokens = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_`|~")
      let reserved = ["content-length", "transfer-encoding", "content-encoding", "connection",
                      "upgrade", "host", "trailer", "te", "proxy-connection"]
      guard key.unicodeScalars.allSatisfy(tokens.contains), !reserved.contains(key.lowercased()),
        action == .remove || value.unicodeScalars.allSatisfy({ (32...126).contains($0.value) || $0.value == 9 }) else {
        throw RuleError(label + "包含无效的 Header。连接、主机和传输编码头由代理管理。")
      }
    case .query:
      guard stage == .request else { throw RuleError(label + "只能在请求阶段修改查询参数。") }
    case .json:
      guard key.hasPrefix("/"), key.range(of: "~(?![01])", options: .regularExpression) == nil else {
        throw RuleError(label + "请使用 JSON Pointer，例如 /data/status。")
      }
      if action == .set {
        do { _ = try JSONSerialization.jsonObject(with: Data(value.utf8), options: [.fragmentsAllowed]) }
        catch { throw RuleError(label + "的替换值必须是有效的 JSON。") }
      }
    }
  }
}
