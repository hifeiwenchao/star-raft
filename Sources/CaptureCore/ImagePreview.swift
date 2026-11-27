import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// A single, bounded bitmap. Animated formats expose only their first frame.
public struct CapturedImagePreview: @unchecked Sendable {
  public let image: CGImage
  public let pixelWidth: Int
  public let pixelHeight: Int
  public let previewWidth: Int
  public let previewHeight: Int
  public let format: String
}

public enum ImagePreviewError: LocalizedError, Sendable {
  case incompleteBody
  case unavailableBody
  case unsupportedFormat
  case invalidImage
  case excessiveDimensions

  public var errorDescription: String? {
    switch self {
    case .incompleteBody: return "图片正文不完整，无法预览。可查看已捕获的原始数据。"
    case .unavailableBody: return "图片正文已释放或没有可用数据。"
    case .unsupportedFormat: return "当前系统不支持此图片格式的原生预览。"
    case .invalidImage: return "图片数据损坏或不完整，无法预览。"
    case .excessiveDimensions: return "图片尺寸过大，已停止预览以限制内存使用。"
    }
  }
}

public enum ImagePreview {
  public static func isImage(mimeType: String) -> Bool {
    let mime = normalizedMIME(mimeType)
    return mime.hasPrefix("image/") && mime.count > "image/".count
  }

  /// Reads only retained bytes. ImageIO never receives a URL or an external resource.
  public static func decode(_ body: CapturedBody) throws -> CapturedImagePreview {
    guard !body.truncated else { throw ImagePreviewError.incompleteBody }
    guard isImage(mimeType: body.mimeType), normalizedMIME(body.mimeType) != "image/svg+xml" else {
      throw ImagePreviewError.unsupportedFormat
    }
    guard let data = FlowActions.bodyData(body), !data.isEmpty else { throw ImagePreviewError.unavailableBody }
    // The capture limit is 1 MiB per side; retain a hard bound for imported data too.
    guard data.count <= 16 * 1024 * 1024 else { throw ImagePreviewError.excessiveDimensions }
    guard hasCompletePNGChunks(data) else { throw ImagePreviewError.invalidImage }
    let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
      throw ImagePreviewError.unsupportedFormat
    }
    guard CGImageSourceGetStatus(source) == .statusComplete,
      CGImageSourceGetCount(source) > 0,
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
      let height = properties[kCGImagePropertyPixelHeight] as? NSNumber
    else { throw ImagePreviewError.invalidImage }
    let w = width.intValue
    let h = height.intValue
    guard w > 0, h > 0 else { throw ImagePreviewError.invalidImage }
    // Validate before ImageIO decompresses pixels; use division to avoid overflow.
    guard w <= 32_768, h <= 32_768, w <= 64_000_000 / h else {
      throw ImagePreviewError.excessiveDimensions
    }
    let thumbnailOptions: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 2048,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceShouldAllowFloat: false
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
      image.width > 0, image.height > 0, image.width <= 2048, image.height <= 2048,
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    else { throw ImagePreviewError.invalidImage }
    let identifier = CGImageSourceGetType(source) as String?
    let format = identifier.flatMap { UTType($0)?.preferredFilenameExtension }?.uppercased() ?? "IMAGE"
    return CapturedImagePreview(image: image, pixelWidth: w, pixelHeight: h,
      previewWidth: image.width, previewHeight: image.height, format: format == "JPG" ? "JPEG" : format)
  }

  // ImageIO tolerates PNG data with missing end chunks, so check its envelope too.
  private static func hasCompletePNGChunks(_ data: Data) -> Bool {
    guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { return true }
    var offset = 8
    while offset <= data.count - 12 {
      let length = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
      guard length <= data.count - offset - 12 else { return false }
      let isEnd = data[(offset + 4)..<(offset + 8)].elementsEqual([73, 69, 78, 68])
      offset += length + 12
      if isEnd { return length == 0 }
    }
    return false
  }

  private static func normalizedMIME(_ value: String) -> String {
    String(value.split(separator: ";", maxSplits: 1).first ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }
}
