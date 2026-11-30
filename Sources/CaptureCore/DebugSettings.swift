import Foundation

public struct LocalMappingRule: Codable, Identifiable, Equatable, Sendable {
  public var id: String
  public var enabled: Bool
  public var fromURL: String
  public var filePath: String
  public var statusCode: Int
  public var contentType: String

  public init(id: String = UUID().uuidString, enabled: Bool = true, fromURL: String = "", filePath: String = "", statusCode: Int = 200, contentType: String = "") {
    self.id = id; self.enabled = enabled; self.fromURL = fromURL
    self.filePath = filePath; self.statusCode = statusCode; self.contentType = contentType
  }

  private enum CodingKeys: String, CodingKey { case id, enabled, fromURL, filePath, statusCode, contentType }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    enabled = try c.decode(Bool.self, forKey: .enabled)
    fromURL = try c.decode(String.self, forKey: .fromURL)
    filePath = try c.decode(String.self, forKey: .filePath)
    statusCode = try c.decodeIfPresent(Int.self, forKey: .statusCode) ?? 200
    contentType = try c.decodeIfPresent(String.self, forKey: .contentType) ?? ""
  }
}

public struct BreakpointRule: Codable, Identifiable, Equatable, Sendable {
  public var id: String
  public var enabled: Bool
  public var location: String
  public var onRequest: Bool
  public var onResponse: Bool

  public init(id: String = UUID().uuidString, enabled: Bool = true, location: String = "", onRequest: Bool = true, onResponse: Bool = false) {
    self.id = id; self.enabled = enabled; self.location = location
    self.onRequest = onRequest; self.onResponse = onResponse
  }
}

public struct ThrottleSettings: Codable, Equatable, Sendable {
  public var enabled: Bool
  public var latencyMilliseconds: Int
  public var uploadBytesPerSecond: Int
  public var downloadBytesPerSecond: Int

  public init(enabled: Bool = false, latencyMilliseconds: Int = 0, uploadBytesPerSecond: Int = 0, downloadBytesPerSecond: Int = 0) {
    self.enabled = enabled; self.latencyMilliseconds = latencyMilliseconds
    self.uploadBytesPerSecond = uploadBytesPerSecond; self.downloadBytesPerSecond = downloadBytesPerSecond
  }
}
