import Foundation

/// Pure proxy-dictionary operations, shared by the system adapter and regression tests.
public enum SystemProxyConfiguration {
  private struct ConfigurationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }
  public static func installing(over original: Data?, port: Int) throws -> Data {
    guard (1...65535).contains(port) else { throw ConfigurationError(message: "本机代理端口无效。") }
    var dictionary: [String: Any] = [:]
    if let original {
      guard let decoded = try PropertyListSerialization.propertyList(from: original, format: nil) as? [String: Any] else {
        throw ConfigurationError(message: "系统代理配置格式无效。")
      }
      dictionary = decoded
    }
    for prefix in ["HTTP", "HTTPS"] {
      dictionary[prefix + "Enable"] = 1
      dictionary[prefix + "Proxy"] = "127.0.0.1"
      dictionary[prefix + "Port"] = port
    }
    for key in ["ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable", "SOCKSEnable"] { dictionary[key] = 0 }
    return try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
  }
  public static func matches(current: Data?, installed: Data) -> Bool {
    guard let current,
      let left = try? PropertyListSerialization.propertyList(from: current, format: nil) as? NSDictionary,
      let right = try? PropertyListSerialization.propertyList(from: installed, format: nil) as? NSDictionary else { return false }
    return left.isEqual(right)
  }
}
