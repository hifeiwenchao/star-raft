import CaptureCore
import Foundation
import SwiftUI

private enum ReadingLayout: String {
  case split, request, response
}

struct InspectorContents: View {
  @EnvironmentObject private var store: AppStore
  let flow: CaptureFlow
  @AppStorage("inspectorRequestRatio") private var requestRatio = 0.5
  @AppStorage("inspectorReadingLayout") private var layout = ReadingLayout.split
  @State private var dragStartRatio: Double?

  private var ratio: Double {
    min(0.8, max(0.2, requestRatio.isFinite ? requestRatio : 0.5))
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Picker("阅读布局", selection: $layout) {
          Text("上下分栏").tag(ReadingLayout.split)
          Text("仅请求").tag(ReadingLayout.request)
          Text("仅响应").tag(ReadingLayout.response)
        }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 260)
        Spacer(minLength: 0)
        if layout == .split && abs(ratio - 0.5) > 0.0001 {
          Button("均分") { requestRatio = 0.5 }
            .help("恢复请求与响应各占一半")
        }
      }.font(.system(size: 11)).buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 5).background(.bar)
      Divider()
      GeometryReader { geometry in
        let available = max(0, geometry.size.height - (layout == .split ? 7 : 0))
        let requestHeight = layout == .response ? 0 : layout == .request ? available : available * ratio
        let responseHeight = layout == .request ? 0 : layout == .response ? available : available - requestHeight
        VStack(spacing: 0) {
          MessageInspector(flow: flow, isRequest: true)
            .frame(height: requestHeight).clipped().opacity(layout == .response ? 0 : 1)
            .allowsHitTesting(layout != .response).accessibilityHidden(layout == .response)
          Rectangle().fill(Color.secondary.opacity(0.12))
            .overlay { Capsule().fill(Color.secondary.opacity(0.5)).frame(width: 28, height: 2) }
            .frame(height: layout == .split ? 7 : 0).clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { value in
              guard layout == .split, available > 0 else { return }
              if dragStartRatio == nil { dragStartRatio = ratio }
              requestRatio = min(0.8, max(0.2, (dragStartRatio ?? ratio) + value.translation.height / available))
            }.onEnded { _ in dragStartRatio = nil })
            .accessibilityLabel("请求与响应分割线")
            .accessibilityValue("请求占比 \(Int(ratio * 100))%")
            .accessibilityAdjustableAction { direction in
              requestRatio = min(0.8, max(0.2, ratio + (direction == .increment ? 0.05 : -0.05)))
            }.accessibilityHidden(layout != .split)
          ResponsePreviewSwitcher(flow: flow, rules: store.decryptionRules, visible: layout != .request) {
            MessageInspector(flow: flow, isRequest: false)
          }
            .frame(height: responseHeight).clipped().opacity(layout == .request ? 0 : 1)
            .allowsHitTesting(layout != .request).accessibilityHidden(layout == .request)
        }
      }
    }
  }
}

private enum MessageTab: String, CaseIterable {
  case headers = "Headers"
  case query = "Query String"
  case text = "Text"
  case image = "Image"
  case hex = "Hex"
  case json = "JSON"
  case jsonText = "JSON Text"
  case grid = "Table"
  case raw = "Raw"

  var title: String {
    switch self {
    case .headers: return "请求头"
    case .query: return "参数"
    case .text: return "文本"
    case .image: return "图片"
    case .hex: return "十六进制"
    case .json: return "JSON 树"
    case .jsonText: return "JSON 文本"
    case .grid: return "表格"
    case .raw: return "原始报文"
    }
  }
}

private struct MessageSource: Hashable, Sendable {
  let flowID: String
  let body: CapturedBody?
  let headers: [Header]
  let firstLine: String
  let url: String
}

private struct PreparedMessage: Sendable {
  let json: JSONInspection?
  let hex: String
  let raw: String
}

private struct PreparedQuery: Sendable {
  let name: String
  let value: String
}

private struct MessageInspector: View {
  @EnvironmentObject private var store: AppStore
  let flow: CaptureFlow
  let isRequest: Bool
  @State private var selectedTab: MessageTab
  private struct CachedMessage {
    let source: MessageSource
    let value: PreparedMessage
  }
  private struct PreparationKey: Hashable {
    let source: MessageSource
    let mode: MessageTab
  }
  @State private var cache: [MessageTab: CachedMessage] = [:]
  @State private var queryRows: [PreparedQuery] = []
  @State private var queryURL = ""
  @State private var preparing = false
  @State private var automaticImageSource: String?

  init(flow: CaptureFlow, isRequest: Bool) {
    self.flow = flow
    self.isRequest = isRequest
    let body = isRequest ? flow.requestBody : flow.responseBody
    let headers = isRequest ? flow.requestHeaders : flow.responseHeaders
    let mime = headers.first { $0.name.caseInsensitiveCompare("content-type") == .orderedSame }?.value ?? body?.mimeType ?? ""
    _selectedTab = State(initialValue: ImagePreview.isImage(mimeType: mime) ? .image : isRequest ? .query : .jsonText)
  }

  private var bodyValue: CapturedBody? { isRequest ? flow.requestBody : flow.responseBody }
  private var headers: [Header] { isRequest ? flow.requestHeaders : flow.responseHeaders }
  private var source: MessageSource {
    MessageSource(
      flowID: flow.id, body: bodyValue, headers: headers,
      firstLine: isRequest
        ? "\(flow.method) \(flow.url) \(flow.httpVersion)"
        : "\(flow.httpVersion) \(flow.statusCode.map(String.init) ?? "") \(flow.reason ?? "")",
      url: flow.url)
  }
  private var mode: MessageTab { selectedTab == .grid ? .text : selectedTab == .jsonText ? .json : selectedTab }
  private var current: PreparedMessage? {
    guard let cached = cache[mode], cached.source == source else { return nil }
    return cached.value
  }
  private var paneID: String { flow.id + (isRequest ? ":request:" : ":response:") + selectedTab.rawValue }
  private var imageResource: Bool {
    ImagePreview.isImage(mimeType: headers.first { $0.name.caseInsensitiveCompare("content-type") == .orderedSame }?.value ?? bodyValue?.mimeType ?? "")
  }
  private var tabs: [MessageTab] {
    MessageTab.allCases.filter { (isRequest || $0 != .query) && ($0 != .image || imageResource) }
  }
  private var hasPayload: Bool { bodyValue?.text != nil || bodyValue?.base64 != nil }
  private var copyText: String? {
    if selectedTab == .raw { return current?.raw }
    if selectedTab == .jsonText, let json = current?.json { return json.formatted }
    return bodyValue?.text
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Text(isRequest ? "请求 · Request" : "响应 · Response").fontWeight(.medium)
        if let bodyValue {
          Text(ByteCountFormatter.string(fromByteCount: Int64(bodyValue.byteCount), countStyle: .file))
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 6)
        if selectedTab != .image {
          Button(selectedTab == .raw ? "复制 Raw" : selectedTab == .jsonText ? "复制 JSON" : "复制正文") {
            if let text = copyText { store.copy(text) }
          }.disabled(copyText == nil).help("复制完整捕获内容，不受预览长度限制")
        }
        if let bodyValue {
          Button(store.isSavingBody ? "正在保存…" : selectedTab == .image ? "保存图片…" : "保存正文…") { store.saveBody(bodyValue) }
            .disabled(!hasPayload || store.isSavingBody)
        }
      }
      .font(.system(size: 11)).buttonStyle(.borderless)
      .padding(.horizontal, 10).frame(height: 29).background(.quaternary.opacity(0.45))
      Divider()
      if preparing, current != nil {
        Text("正在更新内容…").font(.system(size: 10)).foregroundStyle(.secondary)
      }
      if let warning = completenessMessage {
        Text(warning).font(.system(size: 10)).foregroundStyle(.secondary)
          .padding(.horizontal, 10).padding(.vertical, 4)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      tabContent.frame(maxWidth: .infinity, maxHeight: .infinity)
      Divider()
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 0) {
          ForEach(tabs, id: \.self) { tab in
            Button { selectedTab = tab } label: {
              Text(tab == .headers && !isRequest ? "响应头" : tab.title).font(.system(size: 11))
                .padding(.horizontal, 10).frame(height: 26)
                .background(selectedTab == tab ? Color.accentColor.opacity(0.15) : .clear)
                .overlay(alignment: .top) {
                  if selectedTab == tab { Rectangle().fill(Color.accentColor).frame(height: 2) }
                }
            }.buttonStyle(.plain).help(tab.rawValue)
          }
        }
      }.background(.quaternary.opacity(0.25))
    }
    .onChange(of: imageResource, initial: true) { _, isImage in
      updateImageSelection(isImage: isImage)
    }
    .onChange(of: flow.id) { _, _ in
      cache.removeAll()
      automaticImageSource = nil
      updateImageSelection(isImage: imageResource)
    }
    .task(id: PreparationKey(source: source, mode: mode)) {
      let capturedSource = source
      let capturedMode = mode
      // Cached representations must not keep a previous streaming prefix or a
      // body released by the retention budget alive, including on header tabs.
      cache = cache.filter { $0.value.source == capturedSource }
      guard [.json, .hex, .raw].contains(capturedMode) else { preparing = false; return }
      if cache[capturedMode]?.source == capturedSource { preparing = false; return }
      preparing = true
      let worker = Task.detached(priority: .utility) { Self.prepare(capturedSource, mode: capturedMode) }
      let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
      guard !Task.isCancelled else { return }
      cache = cache.filter { $0.value.source == capturedSource }
      cache[capturedMode] = CachedMessage(source: capturedSource, value: result)
      preparing = false
    }
    .task(id: flow.url) {
      let url = flow.url
      let worker = Task.detached(priority: .utility) {
        URLComponents(string: url)?.queryItems?.map { PreparedQuery(name: $0.name, value: $0.value ?? "") } ?? []
      }
      let rows = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
      guard !Task.isCancelled else { return }
      queryRows = rows
      queryURL = url
    }
  }

  @ViewBuilder private var tabContent: some View {
    switch selectedTab {
    case .headers:
      InspectorKeyValueTable(rows: headers.enumerated().map {
        InspectorRow(id: "header:\($0.offset)", name: $0.element.name, value: $0.element.value)
      })
    case .query:
      InspectorKeyValueTable(rows: (queryURL == flow.url ? queryRows : []).enumerated().map {
        InspectorRow(id: "query:\($0.offset)", name: $0.element.name, value: $0.element.value)
      })
    case .text:
      if let text = bodyValue?.text { InspectorTextPane(text: text, sourceID: paneID) }
      else { unavailableBody }
    case .image:
      InspectorImagePane(capturedBody: bodyValue).id(paneID)
    case .hex:
      if let current, hasPayload { InspectorTextPane(text: current.hex, sourceID: paneID) }
      else if hasPayload { waitingMessage }
      else { unavailableBody }
    case .grid:
      JSONGridView(text: bodyValue?.text ?? "").id(paneID)
    case .json, .jsonText:
      if let json = current?.json {
        VStack(spacing: 0) {
          if json.limited && selectedTab == .json {
            Text("JSON 树仅显示部分节点；JSON Text、复制及保存保留完整捕获内容。")
              .font(.system(size: 10)).foregroundStyle(.secondary)
              .padding(5).frame(maxWidth: .infinity, alignment: .leading)
          }
          if selectedTab == .json {
            JSONTreeTable(nodes: json.nodes, sourceText: cache[.json]?.source.body?.text ?? "")
          } else {
            InspectorTextPane(text: json.formatted, syntaxJSON: true, sourceID: paneID, allowsFullContent: true)
          }
        }
      } else if preparing || current == nil {
        waitingMessage
      } else {
        emptyMessage(bodyValue?.text == nil
          ? (hasPayload ? "二进制正文无法解析为 JSON，可查看 Hex 或 Raw。" : "暂无 JSON 正文。")
          : "当前正文不是完整有效的 JSON，可查看 Text 或 Raw。")
      }
    case .raw:
      if let current { InspectorTextPane(text: current.raw, sourceID: paneID) }
      else { waitingMessage }
    }
  }

  private func updateImageSelection(isImage: Bool) {
    if isImage, automaticImageSource != flow.id {
      automaticImageSource = flow.id
      selectedTab = .image
    } else if !isImage, selectedTab == .image {
      selectedTab = isRequest ? .query : .jsonText
    }
  }

  private var waitingMessage: some View { emptyMessage("正在准备内容…") }
  private var unavailableBody: some View {
    emptyMessage(hasPayload ? "二进制正文，可查看 Hex 或保存正文。" : "暂无正文。")
  }
  private func emptyMessage(_ message: String) -> some View {
    Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
  }

  private var completenessMessage: String? {
    guard let bodyValue else { return nil }
    switch bodyValue.truncationReason {
    case "omitted": return "此会话副本已省略正文，请使用完整会话查看或重发。"
    case "engine-body-budget": return "引擎正文预算已达上限，已释放此请求较早的正文；转发不受影响。"
    case "retained-body-budget": return "已释放较早请求的正文；原始大小仍保留。"
    case "streamInProgress": return "正文仍在接收，当前仅显示已收到的部分。"
    case "interruptedBody": return "传输已中断，仅保留已收到的部分正文。"
    case "incompleteEncoding": return "压缩编码不完整，可保存收到的原始压缩数据。"
    case "invalidEncoding": return "压缩编码无效，可保存收到的原始压缩数据。"
    case "bodyLimit": return "正文超过 1 MiB，仅显示和保存已捕获的部分。"
    default: return bodyValue.truncated ? "正文不完整，仅显示和保存已捕获的部分。" : nil
    }
  }

  nonisolated private static func prepare(_ source: MessageSource, mode: MessageTab) -> PreparedMessage {
    let json = mode == .json && !Task.isCancelled ? source.body?.text.flatMap(JSONInspection.parse) : nil
    let data = mode == .hex && !Task.isCancelled ? source.body.flatMap(FlowActions.bodyData) : nil
    var hexLines: [String] = []
    if let data, !Task.isCancelled {
      let bytes = Array(data.prefix(4096))
      for offset in stride(from: 0, to: bytes.count, by: 16) {
        let row = Array(bytes[offset..<min(offset + 16, bytes.count)])
        let hex = row.map { String(format: "%02X", $0) }.joined(separator: " ")
        let ascii = String(row.map { (32...126).contains($0) ? Character(UnicodeScalar($0)) : "." })
        hexLines.append(String(format: "%08X  ", offset) + hex.padding(toLength: 47, withPad: " ", startingAt: 0) + "  " + ascii)
      }
      if data.count > 4096 { hexLines.append("仅预览前 4096 字节；保存正文可获取全部已捕获数据。") }
    }
    let headerText = mode == .raw ? source.headers.map { $0.name + ": " + $0.value }.joined(separator: "\r\n") : ""
    let bodyText = source.body?.text ?? (source.body?.base64 == nil ? "" : "[二进制正文，请查看 Hex 或保存正文]")
    let raw = mode == .raw ? source.firstLine + "\r\n" + headerText + "\r\n\r\n" + bodyText : ""
    return PreparedMessage(json: json, hex: hexLines.joined(separator: "\n"), raw: raw)
  }
}
