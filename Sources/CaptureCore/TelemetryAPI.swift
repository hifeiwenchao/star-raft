import Foundation

/// One API origin for the public v1 endpoints. Upload forms use a separate HTTPS origin.
enum TelemetryAPI: String {
  case report, crash
  case upload = "oss_token"
  case feedback = "feedback/submit"

  static let appID = "star-raft"
  static let host = "api.feiwenchao.com"
  typealias Response = (status: Int, retry: String?, data: Data)

  func request(_ body: Data) throws -> URLRequest {
    let limit = self == .report ? 4096 : self == .crash ? 262144 : 32768
    guard body.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
    let url = URL(string: "https://\(Self.host)/api/telemetry/v1/" + rawValue)!
    // Feedback may include up to 45 seconds of server-side image verification.
    let timeout: TimeInterval = self == .feedback ? 60 : self == .report ? 2 : 10
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("StarRaft", forHTTPHeaderField: "User-Agent")
    request.httpShouldHandleCookies = false
    return request
  }

  static func send(_ request: URLRequest) async throws -> Response {
    try Task.checkCancellation()
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false,
      "ProxyAutoConfigEnable": false, "ProxyAutoDiscoveryEnable": false]
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.httpShouldSetCookies = false
    config.timeoutIntervalForResource = request.timeoutInterval
    let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    var data = Data()
    if http.statusCode == 200 {
      for try await byte in bytes {
        guard data.count < 65536 else { throw URLError(.dataLengthExceedsMaximum) }
        data.append(byte)
      }
    }
    return (http.statusCode, http.value(forHTTPHeaderField: "Retry-After"), data)
  }

  static func accepted(_ data: Data) -> Bool {
    guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let code = reply["code"] as? NSNumber, CFGetTypeID(code) != CFBooleanGetTypeID(),
      !CFNumberIsFloatType(code) else { return false }
    return code == 0
  }

  static func retrySeconds(_ value: String?, fallback: Int = 0) -> Int {
    guard let digits = value?.trimmingCharacters(in: .whitespaces),
      digits.wholeMatch(of: #/[0-9]+/#) != nil else { return fallback }
    let delay = Int(digits) ?? Int.max
    return delay == 0 ? fallback : delay
  }

  static func validID(_ id: String) -> Bool {
    guard let uuid = UUID(uuidString: id) else { return false }
    return uuid.uuidString.lowercased() == id && uuid.uuid.6 >> 4 == 4 && uuid.uuid.8 >> 6 == 2
  }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}
