import Foundation

public struct Header: Codable, Hashable, Sendable {
  public var name: String
  public var value: String

  public init(name: String, value: String) {
    self.name = name
    self.value = value
  }
}

public struct CapturedBody: Codable, Hashable, Sendable {
  public var text: String?
  public var base64: String?
  public var byteCount: Int
  public var truncated: Bool
  public var mimeType: String
  public var truncationReason: String?
  public var wireByteCount: Int?

  public init(
    text: String?, base64: String?, byteCount: Int, truncated: Bool, mimeType: String,
    truncationReason: String? = nil, wireByteCount: Int? = nil
  ) {
    self.text = text
    self.base64 = base64
    self.byteCount = byteCount
    self.truncated = truncated
    self.mimeType = mimeType
    self.truncationReason = truncationReason
    self.wireByteCount = wireByteCount
  }

  var retainedBytes: Int {
    // Count the retained representations, including base64 expansion, not wire size.
    (text?.utf8.count ?? 0) + (base64?.utf8.count ?? 0)
  }

  mutating func discardPayload() {
    text = nil
    base64 = nil
    truncated = true
    truncationReason = "retained-body-budget"
  }
}

public struct CaptureFlow: Codable, Identifiable, Hashable, Sendable {
  public var id: String
  public var url: String
  public var method: String
  public var scheme: String
  public var host: String
  public var path: String
  public var port: Int
  public var httpVersion: String
  public var startedAt: Double
  public var endedAt: Double?
  public var statusCode: Int?
  public var reason: String?
  public var requestHeaders: [Header]
  public var responseHeaders: [Header]
  public var requestBody: CapturedBody?
  public var responseBody: CapturedBody?
  public var error: String?
  public var mappedURL: String?
  public var socketDiagnostics: SocketDiagnostics?
  public var webSocket: WebSocketInfo?
  public var socketMessages: [SocketMessage]?
  public var socketDroppedMessages: Int?
  public var annotation: CaptureAnnotation?

  /// The destination actually used by the proxy, retaining the original URL separately.
  public var effectiveURL: String { mappedURL ?? url }

  public init(
    id: String, url: String, method: String, scheme: String, host: String, path: String, port: Int,
    httpVersion: String, startedAt: Double, endedAt: Double?, statusCode: Int?, reason: String?,
    requestHeaders: [Header], responseHeaders: [Header], requestBody: CapturedBody?,
    responseBody: CapturedBody?, error: String?, mappedURL: String? = nil,
    webSocket: WebSocketInfo? = nil, socketMessages: [SocketMessage]? = nil, socketDroppedMessages: Int? = nil
  ) {
    self.id = id
    self.url = url
    self.method = method
    self.scheme = scheme
    self.host = host
    self.path = path
    self.port = port
    self.httpVersion = httpVersion
    self.startedAt = startedAt
    self.endedAt = endedAt
    self.statusCode = statusCode
    self.reason = reason
    self.requestHeaders = requestHeaders
    self.responseHeaders = responseHeaders
    self.requestBody = requestBody
    self.responseBody = responseBody
    self.error = error
    self.mappedURL = mappedURL
    self.webSocket = webSocket
    self.socketMessages = socketMessages
    self.socketDroppedMessages = socketDroppedMessages
  }
}

public struct CaptureEvent: Codable, Sendable {
  public var type: String
  public var flow: CaptureFlow?
  public var message: String?
  public var droppedEvents: Int?
  public var flowID: String?
  public var socketMessage: SocketMessage?
  public var settingsLoaded: Bool?
  public var settingsDigest: String?
  public var breakpointID: String?
  public var breakpointStage: String?

  public init(type: String, flow: CaptureFlow? = nil, message: String? = nil, droppedEvents: Int? = nil,
    flowID: String? = nil, socketMessage: SocketMessage? = nil,
    settingsLoaded: Bool? = nil, settingsDigest: String? = nil,
    breakpointID: String? = nil, breakpointStage: String? = nil) {
    self.type = type
    self.flow = flow
    self.message = message
    self.droppedEvents = droppedEvents
    self.flowID = flowID
    self.socketMessage = socketMessage
    self.settingsLoaded = settingsLoaded
    self.settingsDigest = settingsDigest
    self.breakpointID = breakpointID
    self.breakpointStage = breakpointStage
  }
}

public final class FlowStore {
  public private(set) var flows: [CaptureFlow] = []
  public private(set) var retainedBodyBytes = 0
  public private(set) var retainedSocketBytes = 0
  /// Live connections evicted because the bounded store contained only open sockets.
  public private(set) var evictedOpenSocketCount = 0
  /// New requests omitted to preserve existing open connections at the row limit.
  public private(set) var unretainedRequestCount = 0
  private let maxCount: Int
  private let maxRetainedBodyBytes: Int
  private let maxSocketMessages: Int
  private let maxSocketBytesPerFlow: Int
  private let maxRetainedSocketBytes: Int
  private var socketBytesByFlow: [String: Int] = [:]

  public init(maxCount: Int = 2000, maxRetainedBodyBytes: Int = 64 * 1024 * 1024,
    maxSocketMessages: Int = 500, maxSocketBytesPerFlow: Int = 4 * 1024 * 1024,
    maxRetainedSocketBytes: Int = 8 * 1024 * 1024) {
    self.maxCount = max(0, maxCount)
    self.maxRetainedBodyBytes = max(0, maxRetainedBodyBytes)
    self.maxSocketMessages = max(0, maxSocketMessages)
    self.maxSocketBytesPerFlow = max(0, maxSocketBytesPerFlow)
    self.maxRetainedSocketBytes = max(0, maxRetainedSocketBytes)
  }

  public func clear() {
    flows.removeAll()
    retainedBodyBytes = 0
    retainedSocketBytes = 0
    socketBytesByFlow.removeAll()
    evictedOpenSocketCount = 0
    unretainedRequestCount = 0
  }

  @discardableResult
  public func annotate(_ id: String, with annotation: CaptureAnnotation) -> Bool {
    guard let index = flows.firstIndex(where: { $0.id == id }),
      annotation.note.utf8.count <= CaptureAnnotation.maximumNoteBytes else { return false }
    let value: CaptureAnnotation? = annotation.isEmpty ? nil : annotation
    guard flows[index].annotation != value else { return false }
    flows[index].annotation = value
    return true
  }

  /// Stops representing a persisted or interrupted connection as live. This does
  /// not claim a protocol close frame was received, so closeCode remains nil.
  public func finishOpenSockets(at timestamp: Double = Date().timeIntervalSince1970, reason: String) {
    for index in flows.indices where flows[index].webSocket?.state == "open" {
      flows[index].webSocket?.state = "closed"
      flows[index].webSocket?.endedAt = timestamp
      flows[index].webSocket?.closeReason = reason
    }
  }

  public func apply(_ event: CaptureEvent) {
    if event.type == "webSocketMessage" {
      guard let id = event.flowID, let message = event.socketMessage,
        let index = flows.firstIndex(where: { $0.id == id }),
        !(flows[index].socketMessages ?? []).contains(where: { $0.id == message.id }) else { return }
      if flows[index].socketMessages == nil { flows[index].socketMessages = [] }
      flows[index].socketMessages?.append(message)
      retainedSocketBytes += message.retainedBytes
      socketBytesByFlow[id, default: 0] += message.retainedBytes
      enforceSocketBudget(at: index)
      return
    }
    guard let incoming = event.flow,
      ["request", "update", "response", "error"].contains(event.type)
    else { return }
    if let index = flows.firstIndex(where: { $0.id == incoming.id }) {
      retainedBodyBytes -= bodyBytes(flows[index])
      var merged = incoming
      merged.annotation = flows[index].annotation
      merged.socketMessages = flows[index].socketMessages ?? incoming.socketMessages
      merged.socketDroppedMessages = flows[index].socketDroppedMessages ?? incoming.socketDroppedMessages
      merged.webSocket = incoming.webSocket ?? flows[index].webSocket
      let previousSocketBytes = socketBytesByFlow[incoming.id] ?? 0
      let mergedSocketBytes = flows[index].socketMessages != nil
        ? previousSocketBytes : socketBytes(merged)
      flows[index] = merged
      socketBytesByFlow[incoming.id] = mergedSocketBytes
      retainedSocketBytes += mergedSocketBytes - previousSocketBytes
      retainedBodyBytes += bodyBytes(incoming)
      enforceSocketBudget(at: index)
    } else if event.type == "request" {
      // The engine emits one request event per unique flow ID. Only that event
      // creates rows, so clear/eviction need no ever-growing ID tombstones.
      flows.append(incoming)
      retainedBodyBytes += bodyBytes(incoming)
      let incomingSocketBytes = socketBytes(incoming)
      socketBytesByFlow[incoming.id] = incomingSocketBytes
      retainedSocketBytes += incomingSocketBytes
      while flows.count > maxCount {
        // Preserve live message destinations while ordinary/closed rows can be
        // discarded. A store containing only open sockets still stays bounded.
        let index = flows.firstIndex { $0.webSocket?.state != "open" } ?? 0
        let removed = flows.remove(at: index)
        if removed.id == incoming.id, unretainedRequestCount < Int.max {
          unretainedRequestCount += 1
        }
        retainedBodyBytes -= bodyBytes(removed)
        retainedSocketBytes -= socketBytesByFlow.removeValue(forKey: removed.id) ?? 0
        if removed.webSocket?.state == "open", evictedOpenSocketCount < Int.max {
          evictedOpenSocketCount += 1
        }
      }
      if !flows.isEmpty { enforceSocketBudget(at: flows.count - 1) }
    }
    enforceBodyBudget()
  }

  private func bodyBytes(_ flow: CaptureFlow) -> Int {
    (flow.requestBody?.retainedBytes ?? 0) + (flow.responseBody?.retainedBytes ?? 0)
  }

  private func socketBytes(_ flow: CaptureFlow) -> Int {
    (flow.socketMessages ?? []).reduce(0) { $0 + $1.retainedBytes }
  }
  private func dropOldestSocket(at index: Int) {
    guard let first = flows[index].socketMessages?.first else { return }
    retainedSocketBytes -= first.retainedBytes
    socketBytesByFlow[flows[index].id, default: 0] -= first.retainedBytes
    flows[index].socketMessages?.removeFirst()
    let previous = flows[index].socketDroppedMessages ?? 0
    flows[index].socketDroppedMessages = previous < Int.max ? previous + 1 : Int.max
  }
  private func enforceSocketBudget(at index: Int) {
    var bytes = socketBytesByFlow[flows[index].id] ?? 0
    while let first = flows[index].socketMessages?.first,
      (flows[index].socketMessages?.count ?? 0) > maxSocketMessages || bytes > maxSocketBytesPerFlow {
      bytes -= first.retainedBytes
      dropOldestSocket(at: index)
    }
    while retainedSocketBytes > maxRetainedSocketBytes {
      guard let oldest = flows.indices.filter({ flows[$0].socketMessages?.isEmpty == false }).min(by: {
        (flows[$0].socketMessages?.first?.timestamp ?? 0) < (flows[$1].socketMessages?.first?.timestamp ?? 0)
      }) else { break }
      dropOldestSocket(at: oldest)
    }
  }

  private func enforceBodyBudget() {
    for index in flows.indices {
      guard retainedBodyBytes > maxRetainedBodyBytes else { break }
      if let body = flows[index].requestBody, body.retainedBytes > 0 {
        retainedBodyBytes -= body.retainedBytes
        flows[index].requestBody?.discardPayload()
      }
      guard retainedBodyBytes > maxRetainedBodyBytes else { break }
      if let body = flows[index].responseBody, body.retainedBytes > 0 {
        retainedBodyBytes -= body.retainedBytes
        flows[index].responseBody?.discardPayload()
      }
    }
  }

  public func filter(_ query: String) -> [CaptureFlow] {
    guard !query.isEmpty else { return flows }
    let query = query.lowercased()
    return flows.filter {
      $0.url.lowercased().contains(query)
        || $0.method.lowercased().contains(query)
        || $0.host.lowercased().contains(query)
        || $0.statusCode.map { String($0).contains(query) } == true
    }
  }
}

public enum HARExporter {
  public static func data(for flows: [CaptureFlow], redactSensitive: Bool = false) throws -> Data {
    let object: [String: Any] = [
      "log": [
        "version": "1.2",
        "creator": ["name": "Star-Raft", "version": "1.0"],
        "entries": flows.map { entry(redactSensitive ? FlowActions.redacted($0) : $0) },
      ]
    ]
    return try JSONSerialization.data(
      withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
  }

  private static func headers(_ headers: [Header]) -> [[String: String]] {
    headers.map { ["name": $0.name, "value": $0.value] }
  }

  private static func truncationMetadata(_ body: CapturedBody) -> [String: Any] {
    var result: [String: Any] = [:]
    if body.truncated { result["_starRaftTruncated"] = true }
    if let reason = body.truncationReason { result["_starRaftTruncationReason"] = reason }
    return result
  }

  private static func content(_ body: CapturedBody?) -> [String: Any] {
    guard let body else { return ["size": 0, "mimeType": ""] }
    var result = truncationMetadata(body)
    result["size"] = max(0, body.byteCount)
    result["mimeType"] = body.mimeType
    if let text = body.text { result["text"] = text }
    if let base64 = body.base64 {
      result["text"] = base64
      result["encoding"] = "base64"
    }
    return result
  }

  private static func postData(_ body: CapturedBody) -> [String: Any] {
    var result = truncationMetadata(body)
    result["mimeType"] = body.mimeType
    result["text"] = body.text ?? body.base64 ?? ""
    if body.text == nil, body.base64 != nil { result["_starRaftEncoding"] = "base64" }
    return result
  }

  private static func requestCookies(_ headers: [Header]) -> [[String: Any]] {
    headers.filter { $0.name.lowercased() == "cookie" }.flatMap { header in
      header.value.split(separator: ";").compactMap { part in
        let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard pair.count == 2 else { return nil }
        return [
          "name": pair[0].trimmingCharacters(in: .whitespaces),
          "value": pair[1].trimmingCharacters(in: .whitespaces),
        ]
      }
    }
  }

  private static func responseCookies(_ headers: [Header]) -> [[String: Any]] {
    headers.filter { $0.name.lowercased() == "set-cookie" }.compactMap { header in
      let parts = header.value.split(separator: ";")
      guard let first = parts.first else { return nil }
      let pair = first.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard pair.count == 2 else { return nil }
      var cookie: [String: Any] = [
        "name": pair[0].trimmingCharacters(in: .whitespaces),
        "value": String(pair[1]), "httpOnly": false, "secure": false,
      ]
      for part in parts.dropFirst() {
        let attribute = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let name = attribute[0].trimmingCharacters(in: .whitespaces).lowercased()
        if name == "httponly" { cookie["httpOnly"] = true }
        if name == "secure" { cookie["secure"] = true }
        if attribute.count == 2, ["domain", "path"].contains(name) {
          cookie[name] = attribute[1].trimmingCharacters(in: .whitespaces)
        }
        if attribute.count == 2, name == "expires" {
          let formatter = DateFormatter()
          formatter.locale = Locale(identifier: "en_US_POSIX")
          formatter.timeZone = TimeZone(secondsFromGMT: 0)
          formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
          if let date = formatter.date(
            from: String(attribute[1]).trimmingCharacters(in: .whitespaces))
          {
            cookie["expires"] = ISO8601DateFormatter().string(from: date)
          }
        }
      }
      return cookie
    }
  }

  private static func entry(_ flow: CaptureFlow) -> [String: Any] {
    let rawDuration = ((flow.endedAt ?? flow.startedAt) - flow.startedAt) * 1000
    let duration = rawDuration.isFinite ? max(0, rawDuration) : 0
    let timestamp =
      flow.startedAt.isFinite && abs(flow.startedAt) < 253_402_300_800 ? flow.startedAt : 0
    let query =
      URLComponents(string: flow.url)?.queryItems?.map {
        ["name": $0.name, "value": $0.value ?? ""]
      } ?? []
    var request: [String: Any] = [
      "method": flow.method, "url": flow.url, "httpVersion": flow.httpVersion,
      "cookies": requestCookies(flow.requestHeaders), "headers": headers(flow.requestHeaders),
      "queryString": query, "headersSize": -1,
      "bodySize": flow.requestBody?.wireByteCount.map { max(0, $0) } ?? -1,
    ]
    if let body = flow.requestBody { request["postData"] = postData(body) }
    let response: [String: Any] = [
      "status": flow.statusCode ?? 0, "statusText": flow.reason ?? "",
      "httpVersion": flow.httpVersion, "cookies": responseCookies(flow.responseHeaders),
      "headers": headers(flow.responseHeaders), "content": content(flow.responseBody),
      "redirectURL": flow.responseHeaders.first { $0.name.lowercased() == "location" }?.value ?? "",
      "headersSize": -1, "bodySize": flow.responseBody?.wireByteCount.map { max(0, $0) } ?? -1,
    ]
    var result: [String: Any] = [
      "startedDateTime": ISO8601DateFormatter().string(
        from: Date(timeIntervalSince1970: timestamp)),
      "time": duration, "request": request, "response": response, "cache": [:] as [String: Any],
      "timings": ["send": 0, "wait": duration, "receive": 0],
    ]
    if flow.endedAt == nil { result["_starRaftIncomplete"] = true }
    if let error = flow.error { result["_starRaftError"] = error }
    if let mappedURL = flow.mappedURL { result["_starRaftMappedURL"] = mappedURL }
    if let socket = flow.webSocket, let data = try? JSONEncoder().encode(socket),
      let object = try? JSONSerialization.jsonObject(with: data) { result["_starRaftWebSocket"] = object }
    if let messages = flow.socketMessages, let data = try? JSONEncoder().encode(messages),
      let object = try? JSONSerialization.jsonObject(with: data) { result["_starRaftSocketMessages"] = object }
    if let dropped = flow.socketDroppedMessages { result["_starRaftSocketDroppedMessages"] = dropped }
    return result
  }
}
