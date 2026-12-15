import Foundation
import CaptureCore

let input = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let content = try SessionEnvelope.open(input, password: "测试-Interop-1")
let rows = try CaptureSessionCodec.flows(from: content)
precondition(rows.first?.annotation?.isFavorite == true && rows.first?.socketMessages?.first?.mqtt?.first?.topic == "sample")
let result = try SessionEnvelope.seal(CaptureSessionCodec.data(for: rows), password: "测试-Interop-1")
try result.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
