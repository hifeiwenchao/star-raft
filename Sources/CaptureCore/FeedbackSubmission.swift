import Foundation

/// An operation owns one request ID and the exact bytes of any unacknowledged submit.
public actor FeedbackSubmission {
  typealias Send = @Sendable (URLRequest) async throws -> TelemetryAPI.Response
  private let send: Send
  private let sleep: @Sendable (Int) async throws -> Void
  private var draft: FeedbackDraft
  // Allow 45 seconds for verification plus network and database time.
  private let bindingMargin: TimeInterval = 60
  private let id = UUID().uuidString.lowercased()
  private var uploaded: [Int: (id: String, until: Date)] = [:]
  private var pending: URLRequest?
  private var receipt: String?
  private var busy = false
  private var conflict = false
  private var retryAt = Date.distantPast
  private let retryDeadline = Date(timeIntervalSinceNow: 86400)

  public var needsOriginalRequest: Bool { pending != nil || conflict }

  public init(_ draft: FeedbackDraft) {
    self.init(draft, send: { try await TelemetryAPI.send($0) })
  }

  init(_ draft: FeedbackDraft, send: @escaping Send,
       sleep: @escaping @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
    self.draft = draft
    self.send = send
    self.sleep = sleep
  }

  private func revise(_ updated: FeedbackDraft) {
    // Match retained images by identity, even if deleting a tile changed their positions.
    var remaining = uploaded
    uploaded.removeAll()
    for (index, image) in updated.images.enumerated() {
      if let prior = remaining.keys.first(where: { draft.images[$0].id == image.id }) {
        uploaded[index] = remaining.removeValue(forKey: prior)
      }
    }
    draft = updated
  }

  public func submit(draft updated: FeedbackDraft? = nil) async throws -> String {
    if let receipt { return receipt }
    guard !busy else { throw FeedbackError.busy }
    guard !conflict else { throw FeedbackError.conflict }
    guard Date() >= retryAt else { throw FeedbackError.retryLater }
    busy = true
    defer { busy = false }
    try Task.checkCancellation()
    let retrying = pending != nil
    if !retrying {
      if let updated { revise(updated) }
      try await uploadMissing()
      try Task.checkCancellation()
      var fields: [String: Any] = ["app_id": TelemetryAPI.appID, "request_id": id]
      if !draft.content.isEmpty { fields["content"] = draft.content }
      if !draft.email.isEmpty { fields["email"] = draft.email }
      if draft.category != .other { fields["category"] = draft.category.rawValue }
      if !draft.images.isEmpty {
        let deadline = Date(timeIntervalSinceNow: bindingMargin)
        fields["upload_ids"] = try draft.images.indices.map { index -> String in
          guard let item = uploaded[index], item.until > deadline else { throw FeedbackError.credentials }
          return item.id
        }
      }
      pending = try TelemetryAPI.feedback.request(JSONSerialization.data(withJSONObject: fields))
    }
    guard let pending else { throw FeedbackError.invalid }
    let data = try await request(pending, submitting: true, retrying: retrying)
    struct Receipt: Decodable { let feedback_id: String }
    guard TelemetryAPI.accepted(data), let reply = try? JSONDecoder().decode(Reply<Receipt>.self, from: data),
      TelemetryAPI.validID(reply.data.feedback_id) else { throw FeedbackError.uncertain }
    receipt = reply.data.feedback_id
    return reply.data.feedback_id
  }

  private struct Reply<Payload: Decodable>: Decodable {
    let data: Payload
  }

  private func exchange(_ request: URLRequest) async throws -> TelemetryAPI.Response {
    try Task.checkCancellation()
    do { return try await send(request) }
    catch let error as FeedbackError { throw error }
    catch is CancellationError { throw CancellationError() }
    catch {
      try Task.checkCancellation()
      return (503, nil, Data())
    }
  }

  private func request(_ request: URLRequest, submitting: Bool, retrying: Bool = false) async throws -> Data {
    for attempt in 0...2 {
      let (status, retry, response) = try await exchange(request)
      switch status {
      case 200: return response
      case 409:
        conflict = true
        throw FeedbackError.conflict
      case 429, 500...599:
        let seconds = TelemetryAPI.retrySeconds(retry, fallback: status == 429 ? 60 : 0)
        retryAt = Date(timeIntervalSinceNow: Double(seconds))
        let wait = max(attempt == 0 ? 5 : 30, seconds)
        guard submitting, attempt < 2, Double(wait) < retryDeadline.timeIntervalSinceNow else {
          throw FeedbackError.retryLater
        }
        try await sleep(wait)
        guard Date() < retryDeadline else { throw FeedbackError.retryLater }
      case 400, 403, 404, 413, 415, 422:
        // A gateway refusal on a retry cannot tell us whether the first submit was saved.
        if submitting && (retrying || attempt > 0) { throw FeedbackError.uncertain }
        pending = nil
        if status == 422 && submitting { throw FeedbackError.invalid }
        throw submitting ? FeedbackError.unavailable : FeedbackError.upload
      default: throw submitting ? FeedbackError.uncertain : FeedbackError.credentials
      }
    }
    throw FeedbackError.uncertain
  }

  private struct Uploads: Decodable { let uploads: [Form] }
  private struct Form: Decodable {
    let upload_id, upload_url, expires_at, bind_expires_at: String
    let fields: [String: String]

    func validate(for image: FeedbackScreenshot) throws -> (url: URL, expiry: Date, binding: Date) {
      let parser = ISO8601DateFormatter()
      let fractions = ISO8601DateFormatter()
      fractions.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      guard TelemetryAPI.validID(upload_id),
        upload_url.wholeMatch(of: #/https:\/\/[A-Za-z0-9.\-]+(?::443)?\/?/#) != nil,
        let url = URL(string: upload_url, encodingInvalidCharacters: false),
        let host = url.host?.lowercased(), FeedbackDraft.validDomain(host),
        host.hasPrefix(TelemetryAPI.appID + "."),
        host.dropFirst(TelemetryAPI.appID.count + 1).wholeMatch(of: #/oss-[a-z][a-z0-9]*(?:-[a-z0-9]+)+\.aliyuncs\.com/#) != nil,
        expires_at.hasSuffix("Z"), bind_expires_at.hasSuffix("Z"),
        let expiry = parser.date(from: expires_at) ?? fractions.date(from: expires_at),
        let binding = parser.date(from: bind_expires_at) ?? fractions.date(from: bind_expires_at),
        expiry < binding, expiry > Date(),
        fields["Content-Type"] == image.contentType, fields["success_action_status"] == "201",
        fields["Cache-Control"] == "no-store", fields["x-oss-forbid-overwrite"] == "true",
        fields["x-oss-signature-version"] == "OSS4-HMAC-SHA256",
        ["key", "policy", "x-oss-credential", "x-oss-date", "x-oss-signature"].allSatisfy({ fields[$0]?.isEmpty == false }),
        fields.keys.allSatisfy({ $0.lowercased() != "file" && $0.wholeMatch(of: #/[A-Za-z0-9_.\-]+/#) != nil })
      else { throw FeedbackError.credentials }
      return (url, expiry, binding)
    }

    func multipart(_ image: FeedbackScreenshot, url: URL) -> URLRequest {
      let boundary = "StarRaft-" + UUID().uuidString
      var body = Data()
      for (key, value) in fields {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8))
      }
      body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"screenshot\"\r\n".utf8))
      body.append(Data("Content-Type: \(image.contentType)\r\n\r\n".utf8))
      body.append(image.data)
      body.append(Data("\r\n--\(boundary)--\r\n".utf8))
      var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
      request.httpMethod = "POST"
      request.httpShouldHandleCookies = false
      request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
      request.httpBody = body
      return request
    }
  }

  private func uploadMissing() async throws {
    let deadline = Date(timeIntervalSinceNow: bindingMargin)
    uploaded = uploaded.filter { $0.value.until > deadline }
    let missing = draft.images.indices.filter { uploaded[$0] == nil }
    guard !missing.isEmpty else { return }
    let files: [[String: Any]] = missing.map { index in
      let image = draft.images[index]
      return ["content_type": image.contentType, "size": image.data.count]
    }
    let body = try JSONSerialization.data(withJSONObject: ["app_id": TelemetryAPI.appID,
      "scene": "feedback_screenshot", "request_id": id, "files": files])
    let data = try await request(TelemetryAPI.upload.request(body), submitting: false)
    guard TelemetryAPI.accepted(data), let reply = try? JSONDecoder().decode(Reply<Uploads>.self, from: data),
      reply.data.uploads.count == missing.count else { throw FeedbackError.credentials }
    let forms = reply.data.uploads
    var identifiers = Set(uploaded.values.map(\.id))
    let grants = try zip(missing, forms).map { index, form in
      guard identifiers.insert(form.upload_id).inserted else { throw FeedbackError.credentials }
      return try form.validate(for: draft.images[index])
    }
    for (offset, index) in missing.enumerated() {
      let grant = grants[offset], form = forms[offset]
      guard Date() < grant.expiry else { throw FeedbackError.credentials }
      let response = try await exchange(form.multipart(draft.images[index], url: grant.url))
      guard response.status == 201 else { throw FeedbackError.upload }
      uploaded[index] = (form.upload_id, grant.binding)
    }
  }
}
