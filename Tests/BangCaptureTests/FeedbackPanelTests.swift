import AppKit
import CaptureCore
import SwiftUI
import XCTest
@testable import BangCapture

final class FeedbackPanelTests: XCTestCase {
  @MainActor func testPanelAllowsValidTextOrImagesAndBulkAddIsAtomic() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("image.png")
    try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAACgAAAAYCAIAAAAH5iiXAAAAFXRFWHRDb21tZW50AC9Vc2Vycy9zZWNyZXTy0wsTAAAAOElEQVR4nO3NsQEAIAzDsOL/f4Y5D7gD0QM6d3aw9E5jDV6VGmvwqtRYg1elxhq8KjXW4FXzefwAZ/UBL9wJ8XkAAAAASUVORK5CYII=")!.write(to: url)
    let form = FeedbackComposer()
    let emptySize = NSHostingView(rootView: FeedbackPanel(form: form)).fittingSize
    XCTAssertLessThanOrEqual(emptySize.height, 420)
    XCTAssertFalse(form.canSubmit)
    form.content = "启动时出现错误"
    form.category = .bug
    XCTAssertTrue(form.canSubmit)
    form.email = "invalid"
    XCTAssertEqual(form.validation, .email)
    XCTAssertFalse(form.canSubmit)
    form.email = "u@example.com"
    XCTAssertNil(form.validation)
    XCTAssertTrue(form.canSubmit)
    await form.add([url, dir.appendingPathComponent("missing.png")])
    XCTAssertTrue(form.images.isEmpty)
    await form.add([url, url, url])
    XCTAssertEqual(form.images.count, 3)
    await form.add([url])
    XCTAssertEqual(form.images.count, 3)
    form.remove(form.images[1].id)
    XCTAssertEqual(form.images.count, 2)
    XCTAssertTrue(form.canSubmit)
    form.content = ""
    XCTAssertTrue(form.canSubmit)
    let view = NSHostingView(rootView: FeedbackPanel(form: form))
    let size = view.fittingSize
    XCTAssertGreaterThan(size.width, 450)
    XCTAssertLessThanOrEqual(size.width, 760)
    // Only the thumbnail row and its spacing should be added to the editor.
    XCTAssertGreaterThan(size.height - emptySize.height, 70)
    XCTAssertLessThanOrEqual(size.height - emptySize.height, 110)
    form.reset()
    XCTAssertEqual(form.validation, .empty)
    XCTAssertFalse(form.canSubmit)
    XCTAssertTrue(form.images.isEmpty)
    XCTAssertTrue(form.email.isEmpty)
  }
}
