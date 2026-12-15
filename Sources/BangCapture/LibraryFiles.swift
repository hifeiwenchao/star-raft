import AppKit
import Foundation
import CaptureCore
import UniformTypeIdentifiers

@MainActor enum LibraryFiles {
  static func load<T: Decodable>(_ type: T.Type, limit: Int) throws -> T? {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.message = "仅导入来自可信来源的文件，使用前请核对内容。"
    guard panel.runModal() == .OK, let url = panel.url else { return nil }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: limit + 1) ?? Data()
    guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
    return try JSONDecoder().decode(type, from: data)
  }
  static func save<T: Encodable>(_ value: T, name: String, limit: Int) throws {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = name
    panel.allowedContentTypes = [.json]
    panel.message = "文件可能包含密钥和凭证，将以明文保存，请妥善保管。"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    let data = try JSONEncoder().encode(value)
    guard data.count <= limit else { throw RequestDraft.DraftError("文件过大，无法导出。") }
    try data.write(to: url, options: .atomic)
  }
}
