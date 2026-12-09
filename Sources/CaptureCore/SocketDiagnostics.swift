import Foundation

/// Transport milestones reported by the proxy. Imported older sessions can lack them.
public struct SocketDiagnostics: Codable, Hashable, Sendable {
  public var clientConnected: Double?
  public var clientTLS: Double?
  public var serverConnected: Double?
  public var serverTLS: Double?
  public var responseAt: Double?
}
