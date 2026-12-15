import Foundation

public enum MQTTListener {
  public static func mode(target: String, port: Int, proxyPort: Int) throws -> String? {
    guard !target.isEmpty else { return nil }
    guard (1024...65535).contains(port), port != proxyPort,
      let parts = URLComponents(string: target), let scheme = parts.scheme, ["mqtt", "mqtts"].contains(scheme),
      let host = parts.host, !host.isEmpty, host.utf8.count <= 253,
      host.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46].contains($0) }),
      parts.path.isEmpty, parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
      target == scheme + "://" + host + (parts.port.map { ":\($0)" } ?? "") else {
      throw RequestDraft.DraftError("请使用 mqtt://主机:端口 或 mqtts://主机:端口，监听端口需为 1024–65535 且与 HTTP 代理不同。")
    }
    let remote = parts.port ?? (scheme == "mqtts" ? 8883 : 1883)
    guard (1...65535).contains(remote), !(["localhost", "127.0.0.1", "0.0.0.0"].contains(host.lowercased()) && [port, proxyPort].contains(remote)) else {
      throw RequestDraft.DraftError("请检查上游端口，不能转发回本地监听地址。")
    }
    let transport = scheme == "mqtts" ? "tls" : "tcp"
    return "reverse:\(transport)://\(host):\(remote)@127.0.0.1:\(port)"
  }
}
