import CaptureCore
import Foundation

@main struct ReplayHarness {
  static func main() async throws {
    let args = CommandLine.arguments
    let port = Int(args[1])!
    let ca = URL(fileURLWithPath: args[2])
    let http = args[3], https = args[4]
    let bytes = Data([0, 255, 39, 10, 128])
    let draft = RequestDraft(method: "POST", url: http + "/echo?literal=%24%28unused%29", headers: [
      .init(name: "X-Repeat", value: "first"), .init(name: "X-Repeat", value: "second"),
      .init(name: "Content-Type", value: "application/octet-stream"),
      .init(name: "Content-Length", value: "999"), .init(name: "X-Empty", value: "")
    ], bodyBase64: bytes.base64EncodedString())
    let posted = try await ReplayClient.send(draft, port: port, certificate: ca)
    precondition(posted == "200")
    let secure = try await ReplayClient.send(.init(method: "GET", url: https + "/secure"), port: port, certificate: ca)
    precondition(secure == "200", "current CA must verify HTTPS")
    let redirect = try await ReplayClient.send(.init(method: "GET", url: http + "/redirect"), port: port, certificate: ca)
    precondition(redirect == "302", "must not automatically follow redirect")
    let head = try await ReplayClient.send(.init(method: "HEAD", url: http + "/head"), port: port, certificate: ca)
    precondition(head == "200", "HEAD must not wait for an advertised body")
    let slow = Task { try await ReplayClient.send(.init(method: "GET", url: http + "/slow"), port: port, certificate: ca) }
    try await Task.sleep(for: .milliseconds(200))
    let start = Date()
    slow.cancel()
    do { _ = try await slow.value; preconditionFailure("canceled request succeeded") }
    catch { precondition(error is CancellationError) }
    precondition(Date().timeIntervalSince(start) < 2, "cancellation left curl running")
    print("PASS replay binary, repeated/empty headers, HTTPS CA, no redirect, HEAD and cancellation")
  }
}
