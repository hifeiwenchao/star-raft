import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum FeedbackError: LocalizedError, Sendable, Equatable {
  case offline, empty, content, email, count, size, dimensions, image, confirmation
  case busy, retryLater, credentials, upload, invalid, conflict, uncertain, unavailable

  public var errorDescription: String? {
    switch self {
    case .offline: return "反馈服务尚未开放，内容仅在本机预览。"
    case .empty: return "请填写反馈内容或添加图片。"
    case .content: return "正文限 2000 个字符，请移除特殊控制字符。"
    case .email: return "请填写一个有效邮箱，或留空。"
    case .count: return "每条反馈最多添加 3 张图片。"
    case .size: return "每张图片须在 5 MiB 以内。"
    case .dimensions: return "单边不能超过 8192 像素，总像素不能超过 2000 万。"
    case .image: return "请使用完整的静态 PNG、JPEG 或 WebP 图片。"
    case .confirmation: return "请先确认图片可以公开展示。"
    case .busy: return "正在提交，请稍候。"
    case .retryLater: return "请求频繁或服务暂不可用，请稍后原样重试。"
    case .credentials: return "图片上传凭证无效或已过期，请重试。"
    case .upload: return "图片上传失败，尚未提交。请重试未完成的图片。"
    case .invalid: return "请检查内容、邮箱或图片，修改后重试。"
    case .conflict: return "此次反馈编号已被使用。请勿重复提交。"
    case .uncertain: return "未获得有效回执，请原样重试。"
    case .unavailable: return "反馈服务暂不可用，请稍后再试。"
    }
  }
}

public enum FeedbackCategory: String, CaseIterable, Sendable {
  case bug, suggestion, other

  public var label: String {
    switch self {
    case .bug: return "问题"
    case .suggestion: return "建议"
    case .other: return "其他"
    }
  }
}

public struct FeedbackDraft: Sendable {
  public static let privacy = "图片将通过公开链接展示，拿到链接的人无需登录即可查看。请先遮挡账号、密钥和个人信息。邮箱选填，仅用于联系。反馈和图片保留 90 天，下架后也无法收回他人已保存的副本。"
  public let content: String
  public let category: FeedbackCategory
  public let email: String
  public let images: [FeedbackScreenshot]

  public static func normalize(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
  }

  private static func validMail(_ mail: String) -> Bool {
    let parts = mail.split(separator: "@", omittingEmptySubsequences: false)
    guard mail.utf8.count <= 254, parts.count == 2, !mail.hasPrefix("."), !mail.contains(".."),
      !parts[0].hasSuffix("."), parts[0].wholeMatch(of: #/[\w!#$%&'*+/=?^_~{|}.-]+/#) != nil,
      parts[1].wholeMatch(of: #/[\w.\-]+/#) != nil,
      let domain = URL(string: "https://" + parts[1])?.host?.lowercased() else { return false }
    guard let last = domain.split(separator: ".").last,
      !["test", "local", "localhost", "invalid", "onion"].contains(String(last)) else { return false }
    return validDomain(domain)
  }

  static func validDomain(_ domain: String) -> Bool {
    let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
    guard domain.utf8.count <= 253, labels.count > 1, labels.last?.last?.isLetter == true else { return false }
    return labels.allSatisfy { $0.wholeMatch(of: #/[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?/#) != nil }
  }

  public init(content: String = "", category: FeedbackCategory = .other, email: String = "",
              images: [FeedbackScreenshot] = []) throws {
    let text = Self.normalize(content)
    guard images.count <= 3 else { throw FeedbackError.count }
    guard text.unicodeScalars.count <= 2000, !text.unicodeScalars.contains(where: {
      ($0.value < 32 && $0.value != 9 && $0.value != 10) || $0.value == 127
    }) else { throw FeedbackError.content }
    self.content = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text
    guard !self.content.isEmpty || !images.isEmpty else { throw FeedbackError.empty }
    let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
    guard mail.isEmpty || Self.validMail(mail) else { throw FeedbackError.email }
    self.email = mail
    self.category = category
    self.images = images
  }
}

/// Keep only a flattened rendering. No original file name, path, EXIF or user comments.
public struct FeedbackScreenshot: Sendable, Identifiable {
  public let id = UUID()
  public let data: Data
  public let contentType: String
  private static let limit = 5 << 20

  public init(file: URL) throws {
    guard file.isFileURL, (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
      let handle = try? FileHandle(forReadingFrom: file) else { throw FeedbackError.image }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: Self.limit + 1) else { throw FeedbackError.image }
    try self.init(data: data)
  }

  public init(data sourceData: Data) throws {
    guard 1...Self.limit ~= sourceData.count else { throw FeedbackError.size }
    guard let source = CGImageSourceCreateWithData(sourceData as CFData, nil),
      let type = CGImageSourceGetType(source) as String?,
      [UTType.png.identifier, UTType.jpeg.identifier, UTType.webP.identifier].contains(type),
      CGImageSourceGetCount(source) == 1,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int else { throw FeedbackError.image }
    guard (1...8192).contains(width), (1...8192).contains(height), width * height <= 20_000_000
    else { throw FeedbackError.dimensions }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: max(width, height)]
    guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
      let context = CGContext(data: nil, width: decoded.width, height: decoded.height, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw FeedbackError.image }
    let bounds = CGRect(x: 0, y: 0, width: decoded.width, height: decoded.height)
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(bounds)
    context.draw(decoded, in: bounds)
    guard let pixels = context.makeImage() else { throw FeedbackError.image }

    func encode(_ format: UTType) throws -> Data {
      let result = NSMutableData()
      guard let dest = CGImageDestinationCreateWithData(result, format.identifier as CFString, 1, nil)
      else { throw FeedbackError.image }
      let options: [CFString: Any] = format == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.9] : [:]
      CGImageDestinationAddImage(dest, pixels, options as CFDictionary)
      guard CGImageDestinationFinalize(dest) else { throw FeedbackError.image }
      return result as Data
    }
    if type != UTType.jpeg.identifier {
      let png = try encode(.png)
      if png.count <= Self.limit {
        data = png
        contentType = "image/png"
        return
      }
    }
    data = try encode(.jpeg)
    guard data.count <= Self.limit else { throw FeedbackError.size }
    contentType = "image/jpeg"
  }
}
