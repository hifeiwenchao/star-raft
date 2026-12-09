import Foundation
import Darwin
enum HarnessError: Error { case transitionTimeout }

@main struct RuntimeHarness {
 @MainActor static func main() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  func script(_ body: String, _ name: String) throws -> String {
   let path = dir.appendingPathComponent(name)
   try ("#!/bin/sh\n" + body).write(to: path, atomically: true, encoding: .utf8)
   try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
   return path.path
  }
  func until(_ predicate: () -> Bool) async throws {
   for _ in 0..<300 {
    if predicate() { return }
    try await Task.sleep(for: .milliseconds(50))
   }
   throw HarnessError.transitionTimeout
  }
  let fake = try script("echo $$ > '\(dir.path)/pid'; echo \"$STAR_RAFT_PROXY_SETTINGS\" > '\(dir.path)/settings-env'; printf '{\"type\":'; /bin/sleep 0.1; printf '\"ready\"}\\n'; exec /bin/sleep 20\n", "ready")
  let bundle = dir.appendingPathComponent("星舟 Copy.app")
  let bundled = bundle.appendingPathComponent("Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump")
  try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
  precondition(CaptureEngine.discoverExecutable(bundleURL: bundle) == nil)
  try FileManager.default.copyItem(atPath: fake, toPath: bundled.path)
  precondition(CaptureEngine.discoverExecutable(bundleURL: bundle) == bundled.path)
  precondition(CaptureEngine.discoverExecutable(preferred: fake, bundleURL: bundle) == fake)
  precondition(CaptureEngine.discoverExecutable(preferred: dir.appendingPathComponent("stale").path, bundleURL: bundle) == bundled.path)
  precondition(CaptureEngine.discoverExecutable(preferred: dir.path, bundleURL: bundle) == bundled.path)
  let engine = CaptureEngine()
  defer { engine.shutdown() }
  let settingsFile = dir.appendingPathComponent("proxy settings.json")
  engine.start(port: 12345, executable: fake, confDirectory: dir, proxySettingsFile: settingsFile)
  try await until { engine.state == .running }
  let receivedSettingsPath = try String(contentsOf: dir.appendingPathComponent("settings-env"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
  precondition(receivedSettingsPath == settingsFile.path)
  engine.stop()
  try await until { engine.state == .stopped }
  engine.start(port: 12345, executable: fake, confDirectory: dir)
  try await until { engine.state == .running }
  engine.shutdown()
  let pid = Int32(try String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
  precondition(kill(pid, 0) != 0, "shutdown must reap owned PID")
  let failure = try script("printf 'address already in use' >&2; exit 1\n", "failure")
  engine.start(port: 12345, executable: failure, confDirectory: dir)
  try await until { if case .failed = engine.state { return true }; return false }
  precondition(engine.lastDiagnostic.contains("address already"), "stderr must drain before termination")
  let flood = try script("/usr/bin/head -c 100000 /dev/zero >&2; printf '{\"type\":\"ready\"}\\n'; exec /bin/sleep 20\n", "flood")
  engine.start(port: 12345, executable: flood, confDirectory: dir)
  try await until { engine.state == .running }
  precondition(engine.lastDiagnostic.utf8.count <= 65536, "diagnostics must be bounded")
  engine.shutdown()
  try await Task.sleep(for: .milliseconds(200))
  precondition(engine.state == .stopped, "late callbacks cannot resurrect closed session")
  if let realEngine = CaptureEngine.discoverExecutable() {
   let listener = socket(AF_INET, SOCK_STREAM, 0)
   defer { close(listener) }
   var address = sockaddr_in()
   address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
   address.sin_family = sa_family_t(AF_INET)
   address.sin_addr.s_addr = INADDR_ANY
   let bound = withUnsafePointer(to: &address) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
   }
   precondition(bound == 0 && listen(listener, 1) == 0)
   var length = socklen_t(MemoryLayout<sockaddr_in>.size)
   _ = withUnsafeMutablePointer(to: &address) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
   }
   var everRunning = false
   engine.onState = { if $0 == .running { everRunning = true } }
   engine.start(port: Int(UInt16(bigEndian: address.sin_port)), executable: realEngine, confDirectory: dir.appendingPathComponent("real-ca"))
   try await until { if case .failed = engine.state { return true }; return false }
   precondition(!everRunning, "occupied port cannot announce ready")
   engine.shutdown()
  } else { fatalError("Install star-raft mitmdump before running runtime tests") }
  print("RuntimeHarness: chunking, stop, restart, stderr drain, bounded diagnostics, shutdown PID cleanup, stale callbacks, real occupied port passed")
 }
}
