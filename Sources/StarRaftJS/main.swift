import Foundation
import JavaScriptCore
import Darwin

struct WorkerFailure: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

func run() throws -> String {
  let input = FileHandle.standardInput.readDataToEndOfFile()
  guard input.count <= 4 * 1024 * 1024,
        var request = try JSONSerialization.jsonObject(with: input) as? [String: Any],
        let script = request.removeValue(forKey: "script") as? String,
        let encoded = request.removeValue(forKey: "body") as? String,
        let bytes = Data(base64Encoded: encoded), let js = JSContext() else {
    throw WorkerFailure("无效的解密请求")
  }
  request["bodyText"] = String(decoding: bytes, as: UTF8.self)
  request["bodyBase64"] = encoded
  let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
  let bundled = executable.deletingLastPathComponent().appendingPathComponent("../Resources/engine/crypto-js.js")
  let source = URL(fileURLWithPath: "Sources/StarRaftJS/Resources/crypto-js.js")
  let library = FileManager.default.fileExists(atPath: bundled.path) ? bundled : source
  func evaluate(_ code: String) throws -> JSValue {
    js.exception = nil
    let value = js.evaluateScript(code)
    if let error = js.exception { throw WorkerFailure(String((error.toString() ?? "JavaScript 错误").prefix(1024))) }
    guard let value else { throw WorkerFailure("未返回结果") }
    return value
  }
  _ = try evaluate(String(contentsOf: library, encoding: .utf8))
  js.setObject(request, forKeyedSubscript: "__context" as NSString)
  _ = try evaluate("""
    const context = __context;
    const words = CryptoJS.enc.Base64.parse(context.bodyBase64);
    const body = Uint8Array.from({length: words.sigBytes}, (_, i) =>
        (words.words[i >>> 2] >>> (24 - (i % 4) * 8)) & 255);
    """)
  _ = try evaluate(script)
  let value = try evaluate("""
    (() => {
      const value = decrypt(body, context);
      if (value === undefined || (value && typeof value.then === "function"))
        throw new Error("decrypt 必须同步返回文本或 JSON");
      return typeof value === "string" ? value : JSON.stringify(value);
    })()
    """)
  guard let result = value.toString(), result.utf8.count <= 1024 * 1024 else {
    throw WorkerFailure("明文超过 1 MiB 或无法转换为文本")
  }
  return result
}

alarm(6)
let reply: [String: String]
do { reply = ["text": try run()] }
catch { reply = ["error": error.localizedDescription] }
if let data = try? JSONEncoder().encode(reply) { FileHandle.standardOutput.write(data) }
