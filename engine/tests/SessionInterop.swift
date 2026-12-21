import Foundation
import CaptureCore

let input = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let encrypted = SessionEnvelope.encrypted(input)
let content = encrypted ? try SessionEnvelope.open(input, password: "测试-Interop-1") : input
let rows = try CaptureSessionCodec.flows(from: content)
let encoded = try CaptureSessionCodec.data(for: rows)
let result = encrypted ? try SessionEnvelope.seal(encoded, password: "测试-Interop-1") : encoded
try result.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
