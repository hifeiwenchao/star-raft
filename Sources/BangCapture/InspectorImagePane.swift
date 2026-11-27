import AppKit
import CaptureCore
import SwiftUI

struct InspectorImagePane: View {
  let capturedBody: CapturedBody?
  private enum Preparation: Sendable {
    case ready(CapturedImagePreview)
    case failed(String)
  }
  @State private var result: Preparation?
  @State private var completedBody: CapturedBody?

  var body: some View {
    Group {
      if let source = capturedBody, completedBody == source, let result {
        switch result {
        case .ready(let preview):
          VStack(spacing: 0) {
            GeometryReader { geometry in
              let width = CGFloat(preview.previewWidth)
              let height = CGFloat(preview.previewHeight)
              let scale = max(0, min(1, min((geometry.size.width - 24) / width, (geometry.size.height - 24) / height)))
              Image(decorative: preview.image, scale: 1)
                .resizable().interpolation(.high)
                .frame(width: width * scale, height: height * scale)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("图片预览，\(preview.pixelWidth) × \(preview.pixelHeight) 像素")
            }.background(TransparencyGrid())
            HStack(spacing: 8) {
              Text("\(preview.pixelWidth) × \(preview.pixelHeight) 像素")
              Text(preview.format).textCase(.uppercase)
              Spacer()
              if preview.previewWidth < preview.pixelWidth || preview.previewHeight < preview.pixelHeight {
                Text("已缩小预览，保存保留原始图片")
              } else { Text("适应窗口") }
            }.font(.system(size: 10)).foregroundStyle(.secondary)
              .padding(.horizontal, 10).padding(.vertical, 5).background(.bar)
          }
        case .failed(let message):
          placeholder(message, symbol: "photo.badge.exclamationmark")
        }
      } else if capturedBody == nil {
        placeholder("暂无图片正文。", symbol: "photo")
      } else {
        ProgressView("正在准备图片…").controlSize(.small)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .task(id: capturedBody) {
      guard let source = capturedBody else { result = nil; completedBody = nil; return }
      let worker = Task.detached(priority: .utility) { () -> Preparation in
        do { return .ready(try await InspectorImageDecoder.shared.decode(source)) }
        catch { return .failed(error.localizedDescription) }
      }
      let value = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
      guard !Task.isCancelled else { return }
      result = value
      completedBody = source
    }
  }

  private func placeholder(_ message: String, symbol: String) -> some View {
    VStack(spacing: 8) {
      Image(systemName: symbol).font(.system(size: 25)).foregroundStyle(.tertiary)
      Text(message).font(.callout).multilineTextAlignment(.center)
      Text("可切换十六进制查看，或保存已捕获的正文。")
        .font(.caption).foregroundStyle(.secondary)
    }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// Serialize native decoders: rapid request switching cannot start several large
/// ImageIO decompressions at once. Canceled queued work never reaches ImageIO.
private actor InspectorImageDecoder {
  static let shared = InspectorImageDecoder()
  func decode(_ body: CapturedBody) throws -> CapturedImagePreview {
    try Task.checkCancellation()
    let image = try ImagePreview.decode(body)
    try Task.checkCancellation()
    return image
  }
}

private struct TransparencyGrid: View {
  var body: some View {
    Canvas { context, size in
      let tile: CGFloat = 12
      context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(nsColor: .textBackgroundColor)))
      for row in 0..<Int(ceil(size.height / tile)) {
        for column in 0..<Int(ceil(size.width / tile)) where (row + column).isMultiple(of: 2) {
          context.fill(Path(CGRect(x: CGFloat(column) * tile, y: CGFloat(row) * tile, width: tile, height: tile)),
            with: .color(.secondary.opacity(0.08)))
        }
      }
    }.accessibilityHidden(true)
  }
}
