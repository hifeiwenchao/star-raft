import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import CaptureCore

final class ImagePreviewTests: XCTestCase {
  func testRecognizesImageMIMEWithoutTreatingOtherBodiesAsImages() {
    XCTAssertTrue(ImagePreview.isImage(mimeType: " IMAGE/PNG; charset=binary "))
    XCTAssertTrue(ImagePreview.isImage(mimeType: "image/svg+xml"))
    XCTAssertFalse(ImagePreview.isImage(mimeType: "application/json"))
    XCTAssertFalse(ImagePreview.isImage(mimeType: "image/"))
  }

  func testDecodesPNGWithAlphaFromCapturedBytes() throws {
    let data = try fixture(type: .png, width: 12, height: 8)
    let result = try ImagePreview.decode(body(data, mime: "image/png"))
    XCTAssertEqual(result.pixelWidth, 12)
    XCTAssertEqual(result.pixelHeight, 8)
    XCTAssertEqual(result.previewWidth, 12)
    XCTAssertEqual(result.previewHeight, 8)
    XCTAssertEqual(result.image.width, 12)
    XCTAssertEqual(result.format, "PNG")
    XCTAssertNotEqual(result.image.alphaInfo, .none)
  }

  func testJPEGPreviewIsActuallyDownsampled() throws {
    let data = try fixture(type: .jpeg, width: 4096, height: 1024)
    let result = try ImagePreview.decode(body(data, mime: "image/jpeg"))
    XCTAssertEqual(result.pixelWidth, 4096)
    XCTAssertEqual(result.pixelHeight, 1024)
    XCTAssertEqual(result.previewWidth, 2048)
    XCTAssertEqual(result.previewHeight, 512)
    XCTAssertEqual(result.image.width, 2048)
    XCTAssertEqual(result.image.height, 512)
    XCTAssertEqual(result.format, "JPEG")
  }

  func testAnimatedGIFUsesFirstFrameOnly() throws {
    let data = try fixture(type: .gif, width: 10, height: 6, frames: 2)
    let result = try ImagePreview.decode(body(data, mime: "image/gif"))
    XCTAssertEqual(result.pixelWidth, 10)
    XCTAssertEqual(result.image.width, 10)
    XCTAssertEqual(result.format, "GIF")
  }

  func testRefusesReleasedTruncatedAndCorruptBodies() throws {
    let data = try fixture(type: .png, width: 8, height: 8)
    var truncated = body(data, mime: "image/png")
    truncated.truncated = true
    XCTAssertThrowsError(try ImagePreview.decode(truncated))
    let released = CapturedBody(text: nil, base64: nil, byteCount: 100, truncated: false, mimeType: "image/png")
    XCTAssertThrowsError(try ImagePreview.decode(released))
    XCTAssertThrowsError(try ImagePreview.decode(body(Data("bad data".utf8), mime: "image/png")))
    let jpeg = try fixture(type: .jpeg, width: 50, height: 50)
    XCTAssertThrowsError(try ImagePreview.decode(body(Data(jpeg.prefix(jpeg.count / 2)), mime: "image/jpeg")))
    XCTAssertThrowsError(try ImagePreview.decode(body(Data(data.dropLast(16)), mime: "image/png")))
  }

  func testRefusesSVGWithoutResolvingExternalReferences() {
    let svg = Data("<svg xmlns='http://www.w3.org/2000/svg'><image href='https://example.com/private.png'/></svg>".utf8)
    XCTAssertThrowsError(try ImagePreview.decode(body(svg, mime: "image/svg+xml")))
  }

  func testRefusesExcessiveSourceDimensionsBeforeRendering() throws {
    var data = try fixture(type: .png, width: 1, height: 1)
    // PNG IHDR width/height are big endian; keep CRC valid for a genuine oversized header.
    data.replaceSubrange(16..<24, with: [0, 1, 0, 0, 0, 1, 0, 0])
    let crc = crc32(data.subdata(in: 12..<29))
    data.replaceSubrange(29..<33, with: [UInt8(crc >> 24), UInt8((crc >> 16) & 255), UInt8((crc >> 8) & 255), UInt8(crc & 255)])
    XCTAssertThrowsError(try ImagePreview.decode(body(data, mime: "image/png")))
  }

  func testRefusesValidPNGExceedingSourcePixelBudget() throws {
    let context = try XCTUnwrap(CGContext(data: nil, width: 8192, height: 8192, bitsPerComponent: 8,
      bytesPerRow: 8192, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
    let output = NSMutableData()
    let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    let data = output as Data
    XCTAssertThrowsError(try ImagePreview.decode(body(data, mime: "image/png"))) { error in
      guard case ImagePreviewError.excessiveDimensions = error else { return XCTFail("Expected pixel budget guard, got \(error)") }
    }
  }

  func testAVIFUsesNativeDecoderWhenAvailable() throws {
    let type = "public.avif" as CFString
    guard (CGImageDestinationCopyTypeIdentifiers() as! [String]).contains(type as String) else {
      throw XCTSkip("This OS cannot generate an AVIF fixture")
    }
    let result = try ImagePreview.decode(body(try fixture(typeIdentifier: type, width: 16, height: 8), mime: "image/avif"))
    XCTAssertEqual(result.pixelWidth, 16)
    XCTAssertEqual(result.image.width, 16)
  }

  private func body(_ data: Data, mime: String) -> CapturedBody {
    CapturedBody(text: nil, base64: data.base64EncodedString(), byteCount: data.count, truncated: false, mimeType: mime)
  }

  private func fixture(type: UTType, width: Int, height: Int, frames: Int = 1) throws -> Data {
    try fixture(typeIdentifier: type.identifier as CFString, width: width, height: height, frames: frames)
  }

  private func fixture(typeIdentifier: CFString, width: Int, height: Int, frames: Int = 1) throws -> Data {
    let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 0.5))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try XCTUnwrap(context.makeImage())
    let output = NSMutableData()
    let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, typeIdentifier, frames, nil))
    for _ in 0..<frames { CGImageDestinationAddImage(destination, image, nil) }
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return output as Data
  }

  private func crc32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xffffffff
    for byte in data {
      crc ^= UInt32(byte)
      for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0) }
    }
    return crc ^ 0xffffffff
  }
}
