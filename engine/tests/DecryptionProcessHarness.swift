import CaptureCore
import Foundation

@main struct DecryptionProcessHarness {
  static func main() async throws {
    func execute(_ program: String, _ args: [String] = [], input: Data = Data(),
                 timeout: Double = 3, limit: Int = 2 * 1024 * 1024) throws -> Data {
      try DecryptionProcess.execute(url: URL(fileURLWithPath: program), arguments: args,
        input: input, timeout: timeout, maximumOutput: limit)
    }

    let payload = Data(repeating: 23, count: 512 * 1024)
    let copied = try execute("/bin/cat", input: payload)
    precondition(copied == payload)
    let closed = try execute("/bin/echo", ["done"], input: payload)
    precondition(closed == Data("done\n".utf8))
    do {
      _ = try execute("/usr/bin/yes", limit: 8192)
      fatalError("accepted output past limit")
    } catch { precondition(error.localizedDescription.contains("上限")) }
    let start = ContinuousClock.now
    do {
      _ = try execute("/bin/sleep", ["20"], timeout: 0.1)
      fatalError("accepted timed out script")
    } catch { precondition(error.localizedDescription.contains("超时")) }
    precondition(start.duration(to: .now) < .seconds(2))
    let canceled = Task.detached {
      try DecryptionProcess.execute(url: URL(fileURLWithPath: "/bin/sleep"),
        arguments: ["20"], input: Data())
    }
    try await Task.sleep(for: .milliseconds(100))
    canceled.cancel()
    do {
      _ = try await canceled.value
      fatalError("canceled process completed")
    } catch is CancellationError { }
    let body = CapturedBody(text: nil, base64: Data([0, 13, 255]).base64EncodedString(), byteCount: 3,
      truncated: false, mimeType: "application/octet-stream")
    var flow = CaptureFlow(id: "sample", url: "https://example.test/api", method: "GET", scheme: "https",
      host: "example.test", path: "/api", port: 443, httpVersion: "HTTP/2", startedAt: 1, endedAt: 2,
      statusCode: 200, reason: nil, requestHeaders: [], responseHeaders: [.init(name: "X-Key", value: "test")],
      requestBody: nil, responseBody: body, error: nil)
    let script = """
      from Crypto.Cipher import AES, DES
      def decrypt(body, context):
          assert AES.block_size == 16 and DES.block_size == 8
          assert context["responseHeaders"][0]["name"] == "X-Key"
          return body.hex() + " " + context["url"]
      """
    let plain = try await PythonDecryption.run(script: script, flow: flow)
    precondition(plain == "000dff https://example.test/api")
    let js = "function decrypt(body, ctx) { return CryptoJS.enc.Hex.stringify(CryptoJS.lib.WordArray.create(body)) + ' ' + ctx.url; }"
    let jsPlain = try await PythonDecryption.run(script: js, flow: flow, language: "javascript")
    precondition(jsPlain == plain)
    flow.responseBody?.truncated = true
    do {
      _ = try await PythonDecryption.run(script: script, flow: flow)
      fatalError("accepted truncated ciphertext")
    } catch { precondition(error.localizedDescription.contains("完整")) }

    print("PASS binary response, headers, Python AES/DES imports, CryptoJS and truncated response handling")
    print("PASS bidirectional pipe, closed stdin, bounded output, timeout and cancellation")
  }
}
