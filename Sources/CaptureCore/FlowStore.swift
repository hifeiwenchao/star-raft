import Foundation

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
  // Positions include the number of rows removed from the front so an ordinary
  // FIFO eviction does not reindex every retained request.
  private var positions: [String: Int] = [:]
  private var messageIDs: [String: Set<String>] = [:]
  public private(set) var evictions = 0
  public private(set) var droppedMessages = 0
  private var firstPosition = 0

  private func index(of id: String) -> Int? {
    positions[id].map { $0 - firstPosition }
  }

  public func flow(id: String) -> CaptureFlow? {
    index(of: id).map { flows[$0] }
  }

  private func removeFlow(at index: Int) -> CaptureFlow {
    let removed = flows.remove(at: index)
    messageIDs.removeValue(forKey: removed.id)
    evictions += 1
    positions.removeValue(forKey: removed.id)
    // Pinned open sockets can make eviction land in the middle. Reindex only
    // the smaller side; positions on the other side remain valid.
    if index < flows.count - index {
      firstPosition += 1
      for i in 0..<index { positions[flows[i].id] = firstPosition + i }
    } else {
      for i in index..<flows.count { positions[flows[i].id] = firstPosition + i }
    }
    return removed
  }

  public init(maxCount: Int = 5000, maxRetainedBodyBytes: Int = 64 * 1024 * 1024,
    maxSocketMessages: Int = 2000, maxSocketBytesPerFlow: Int = 8 * 1024 * 1024,
    maxRetainedSocketBytes: Int = 32 * 1024 * 1024) {
    self.maxCount = max(0, maxCount)
    self.maxRetainedBodyBytes = max(0, maxRetainedBodyBytes)
    self.maxSocketMessages = max(0, maxSocketMessages)
    self.maxSocketBytesPerFlow = max(0, maxSocketBytesPerFlow)
    self.maxRetainedSocketBytes = max(0, maxRetainedSocketBytes)
  }

  @discardableResult
  public func removeRequests(_ selected: Set<String>) -> Int {
    let original = flows.count
    flows.removeAll { flow in
      guard selected.contains(flow.id), flow.webSocket?.state != "open" else { return false }
      retainedBodyBytes -= bodyBytes(flow)
      retainedSocketBytes -= socketBytesByFlow.removeValue(forKey: flow.id) ?? 0
      messageIDs.removeValue(forKey: flow.id)
      return true
    }
    firstPosition = 0
    positions = Dictionary(uniqueKeysWithValues: flows.enumerated().map { ($0.element.id, $0.offset) })
    return original - flows.count
  }

  public func clear() {
    flows.removeAll()
    positions.removeAll()
    messageIDs.removeAll()
    evictions = 0
    droppedMessages = 0
    firstPosition = 0
    retainedBodyBytes = 0
    retainedSocketBytes = 0
    socketBytesByFlow.removeAll()
    evictedOpenSocketCount = 0
    unretainedRequestCount = 0
  }

  @discardableResult
  public func clearSocketMessages(for id: String) -> Bool {
    guard let index = index(of: id), flows[index].socketMessages?.isEmpty == false
      || (flows[index].socketDroppedMessages ?? 0) > 0 else { return false }
    retainedSocketBytes -= socketBytesByFlow.removeValue(forKey: id) ?? 0
    // Keep explicit empty values so an incoming flow snapshot cannot restore old history.
    messageIDs.removeValue(forKey: id)
    flows[index].socketMessages = []
    flows[index].socketDroppedMessages = 0
    return true
  }

  @discardableResult
  public func annotate(_ id: String, with annotation: CaptureAnnotation) -> Bool {
    guard let index = index(of: id),
      annotation.note.utf8.count <= CaptureAnnotation.maximumNoteBytes else { return false }
    let value: CaptureAnnotation? = annotation.isEmpty ? nil : annotation
    guard flows[index].annotation != value else { return false }
    flows[index].annotation = value
    return true
  }

  public func markMessage(_ id: String, in flowID: String, with annotation: CaptureAnnotation) -> Bool {
    guard let i = index(of: flowID), let j = flows[i].socketMessages?.firstIndex(where: { $0.id == id }),
      let original = flows[i].socketMessages?[j], annotation.note.utf8.count <= CaptureAnnotation.maximumNoteBytes else { return false }
    let delta = annotation.note.utf8.count - (original.annotation?.note.utf8.count ?? 0)
    guard retainedSocketBytes + delta <= maxRetainedSocketBytes,
      (socketBytesByFlow[flowID] ?? 0) + delta <= maxSocketBytesPerFlow else { return false }
    flows[i].socketMessages?[j].annotation = annotation.isEmpty ? nil : annotation
    retainedSocketBytes += delta
    socketBytesByFlow[flowID, default: 0] += delta
    return true
  }

  /// Neither an offline snapshot nor stopping the engine supplies a protocol end time.
  @discardableResult
  public func finishCapture(reason: CaptureEndReason) -> Bool {
    var changed = false
    for index in flows.indices where flows[index].awaitingEnd {
      flows[index].endCapture(reason)
      changed = true
    }
    return changed
  }

  /// Do not merge headers, bodies, close text or error details collected during a pause.
  public func applyPaused(_ event: CaptureEvent) -> Bool {
    guard ["update", "response", "error"].contains(event.type),
      let incoming = event.flow, let i = index(of: incoming.id), flows[i].awaitingEnd else { return false }
    if let socket = incoming.webSocket {
      guard socket.state == "closed" else { return false }
      flows[i].webSocket = .init(state: "closed", subprotocol: flows[i].webSocket?.subprotocol,
        closeCode: socket.closeCode, endedAt: socket.endedAt)
    } else {
      guard flows[i].webSocket == nil, event.type != "update" || incoming.endedAt != nil || incoming.error != nil
      else { return false }
    }
    flows[i].statusCode = incoming.statusCode ?? flows[i].statusCode
    flows[i].endedAt = incoming.endedAt
    if event.type == "error" || incoming.error != nil { flows[i].error = "暂停录制期间发生网络错误" }
    flows[i].endCapture(.paused)
    return true
  }

  /// Returns whether the persisted session changed. Loss counters are independent.
  @discardableResult
  public func apply(_ event: CaptureEvent) -> Bool {
    if event.type == "webSocketMessage" {
      guard let id = event.flowID, let message = event.socketMessage,
        let index = index(of: id),
        messageIDs[id, default: []].insert(message.id).inserted else { return false }
      if flows[index].socketMessages == nil { flows[index].socketMessages = [] }
      flows[index].socketMessages?.append(message)
      let bytes = message.retainedBytes
      retainedSocketBytes += bytes
      socketBytesByFlow[id, default: 0] += bytes
      enforceSocketBudget(at: index)
      return true
    }
    guard let incoming = event.flow,
      ["request", "update", "response", "error"].contains(event.type)
    else { return false }
    if let index = index(of: incoming.id) {
      var merged = incoming
      merged.annotation = flows[index].annotation
      merged.socketMessages = flows[index].socketMessages ?? incoming.socketMessages
      merged.socketDroppedMessages = flows[index].socketDroppedMessages ?? incoming.socketDroppedMessages
      merged.webSocket = incoming.webSocket ?? flows[index].webSocket
      merged.socketDiagnostics = incoming.socketDiagnostics ?? flows[index].socketDiagnostics
      guard merged != flows[index] else { return false }
      retainedBodyBytes -= bodyBytes(flows[index])
      let previousSocketBytes = socketBytesByFlow[incoming.id] ?? 0
      let mergedSocketBytes = flows[index].socketMessages != nil
        ? previousSocketBytes : socketBytes(merged)
      if flows[index].socketMessages == nil, let messages = merged.socketMessages {
        messageIDs[merged.id] = Set(messages.map(\.id))
      }
      flows[index] = merged
      socketBytesByFlow[incoming.id] = mergedSocketBytes
      retainedSocketBytes += mergedSocketBytes - previousSocketBytes
      retainedBodyBytes += bodyBytes(incoming)
      enforceSocketBudget(at: index)
    } else if event.type == "request" {
      // The engine emits one request event per unique flow ID. Only that event
      // creates rows, so clear/eviction need no ever-growing ID tombstones.
      positions[incoming.id] = firstPosition + flows.count
      flows.append(incoming)
      if let messages = incoming.socketMessages { messageIDs[incoming.id] = Set(messages.map(\.id)) }
      retainedBodyBytes += bodyBytes(incoming)
      let incomingSocketBytes = socketBytes(incoming)
      socketBytesByFlow[incoming.id] = incomingSocketBytes
      retainedSocketBytes += incomingSocketBytes
      while flows.count > maxCount {
        // Preserve live message destinations while ordinary/closed rows can be
        // discarded. A store containing only open sockets still stays bounded.
        let index = flows.firstIndex { $0.annotation?.isPinned != true && $0.webSocket?.state != "open" && $0.annotation?.isFavorite != true }
          ?? flows.firstIndex { $0.annotation?.isPinned != true && $0.webSocket?.state != "open" }
          ?? flows.firstIndex { $0.annotation?.isPinned != true } ?? 0
        let removed = removeFlow(at: index)
        if removed.id == incoming.id, unretainedRequestCount < Int.max {
          unretainedRequestCount += 1
        }
        retainedBodyBytes -= bodyBytes(removed)
        retainedSocketBytes -= socketBytesByFlow.removeValue(forKey: removed.id) ?? 0
        if removed.webSocket?.state == "open", evictedOpenSocketCount < Int.max {
          evictedOpenSocketCount += 1
        }
      }
      guard positions[incoming.id] != nil else { return false }
      enforceSocketBudget(at: flows.count - 1)
    } else {
      return false
    }
    enforceBodyBudget()
    return true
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
    messageIDs[flows[index].id]?.remove(first.id)
    droppedMessages += 1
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
      guard let oldest = flows.indices.lazy.filter({ self.flows[$0].socketMessages?.isEmpty == false }).min(by: {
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
    return FlowActions.filter(flows, query: query, method: "", status: "", host: "")
  }
}
