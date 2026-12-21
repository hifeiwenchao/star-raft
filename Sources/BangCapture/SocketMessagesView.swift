import AppKit
import CaptureCore
import Foundation
import SwiftUI

/// Messages are bounded by FlowStore. Only row summaries are prepared for the
/// table; decoding and formatting the selected payload happens off the UI actor.
struct SocketMessagesView: View {
  @EnvironmentObject private var store: AppStore
  let flow: CaptureFlow
  @State private var workbench = false
  @State private var textWorkbench = false
  @State private var resend: SocketMessage?
  @State private var comparison: MQTTComparisonSelection?
  @State private var reading = SocketMessagesReading()
  @State private var followLatest = false
  @State private var filteredMessages: [SocketMessage] = []
  @State private var query = ""
  @State private var direction = 0
  @State private var selectedID: String?
  @State private var rows: [SocketMessageRow] = []
  @State private var filtering = false
  @State private var preparedKey: FilterKey?

  private struct FilterKey: Hashable {
    let messages: [SocketMessage]
    let query: String
    let direction: Int
  }
  private var messages: [SocketMessage] { reading.messages(live: flow.socketMessages ?? []) }
  private var filterKey: FilterKey { FilterKey(messages: messages, query: query, direction: direction) }
  private var selected: SocketMessage? { messages.first { $0.id == selectedID } }

  var body: some View {
    VStack(spacing: 0) {
      connectionHeader
      messageSearch
      messageActions
      messageSplit
      Text("每连接最多保留 \(store.limits.count) 条 / \(store.limits.perFlow) MiB，所有连接共享 \(store.limits.total) MiB 消息预算；单条最多捕获 \(SocketMessage.maximumBytes / 1024) KiB。")
        .font(.system(size: 10)).foregroundStyle(.secondary)
        .padding(.horizontal, 10).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading).background(.bar)
    }
    .sheet(isPresented: $workbench) { MQTTWorkbench(flowID: flow.id, webSocketText: textWorkbench) }
    .sheet(item: $resend) { SocketResendEditor(flowID: flow.id, message: $0) }
    .sheet(item: $comparison) { MQTTComparisonView(selection: $0) }
    .onChange(of: flow.id) { _, _ in
      reading.resume()
      selectedID = nil
      rows = []
      filteredMessages = []
    }
    .task(id: filterKey) {

      let key = filterKey
      filtering = true
      let cached = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
      let worker = Task.detached(priority: .utility) {
        let filtered = SocketMessagesReading.filtered(key.messages, query: key.query, direction: key.direction)
        return (filtered, SocketMessageRow.make(filtered, cached: cached))
      }
      let value = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
      guard !Task.isCancelled else { return }
      preparedKey = key
      filteredMessages = value.0
      rows = value.1
      if let selectedID, !rows.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
      filtering = false
    }
  }
  private var closeDescription: String {
    var label = "连接关闭"
    if let code = flow.webSocket?.closeCode { label = "关闭代码 \(code)" }
    if let reason = flow.webSocket?.closeReason ?? flow.captureEndReason?.description { label += " · " + InspectorPreview.text(reason) }
    return label
  }
  @ViewBuilder private var connectionHeader: some View {
      let connected: Bool = flow.webSocket?.state == "open"
      let color: Color = connected ? Color.green : Color.secondary
      HStack(spacing: 8) {
        Label(flow.socketProtocolName + (connected ? " 已连接" : " 已关闭"), systemImage: connected ? "circle.fill" : "stop.circle")
          .foregroundStyle(color)
        if flow.isWebSocket, let protocolName = flow.webSocket?.subprotocol, !protocolName.isEmpty {
          Text(protocolName).font(.system(size: 11, design: .monospaced))
        }
        Spacer()
        if let traffic = store.traffic[flow.id] { TrafficLabel(traffic: traffic) }
        if flow.isMQTT {
          Button("MQTT 工作台…") { textWorkbench = false; workbench = true }
        } else {
          Button("追踪 JSON 字段…") { textWorkbench = true; workbench = true }
            .disabled(!messages.contains { $0.text != nil })
        }
        Text("保留 \(messages.count) 条消息").foregroundStyle(.secondary)
      }.font(.system(size: 11)).padding(.horizontal, 10).padding(.vertical, 7).background(.bar)
      if flow.webSocket?.closeCode != nil || flow.webSocket?.closeReason != nil || flow.captureEndReason != nil {
        Text(verbatim: closeDescription)
          .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      if (flow.socketDroppedMessages ?? 0) > 0 {
        Label("已移除 \(flow.socketDroppedMessages ?? 0) 条较早消息；此连接的消息记录不完整。", systemImage: "exclamationmark.triangle")
          .font(.caption).foregroundStyle(.orange).padding(.horizontal, 10).padding(.vertical, 5)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
  }

  @ViewBuilder private var messageSearch: some View {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("搜索消息正文、MQTT Topic 或包类型", text: $query).textFieldStyle(.plain)
        if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
        Picker("消息方向", selection: $direction) {
          Text("全部").tag(0)
          Text("发送").tag(1)
          Text("接收").tag(2)
        }.labelsHidden().frame(width: 90)
      }.font(.system(size: 11)).padding(.horizontal, 10).padding(.vertical, 5)
      Divider()
  }

  @ViewBuilder private var messageActions: some View {
      HStack(spacing: 10) {
        Toggle("自动跟随", isOn: $followLatest).toggleStyle(.checkbox)
        Button(reading.isPaused ? "恢复显示" : "暂停显示") {
          if reading.isPaused { reading.resume() }
          else { reading.pause(messages: messages, count: store.limits.count, mib: store.limits.perFlow) }
        }
        if reading.isPaused { Text("显示已暂停，抓包继续").foregroundStyle(.orange) }
        Spacer(minLength: 0)
        Text("\(rows.count) 条匹配").foregroundStyle(.secondary)
        Button("清空消息") {
          store.clearSocketMessages(for: flow.id)
          if reading.isPaused { reading.pause(messages: []) }
          selectedID = nil
          rows = []
          filteredMessages = []
          preparedKey = nil
        }
        .disabled(store.isSessionBusy || (messages.isEmpty && (flow.socketMessages ?? []).isEmpty && (flow.socketDroppedMessages ?? 0) == 0))
        .help("清空当前连接的全部消息，包括筛选隐藏的消息")
        Button("编辑并重发…") { resend = selected }
          .disabled(!flow.isWebSocket || store.state != .running || flow.webSocket?.state != "open" ||
            selected?.fromClient != true || selected?.truncated != false)
        Button("导出消息 JSON…") { store.exportSocketMessages(flow, messages: filteredMessages) }
          .disabled(filtering || preparedKey != filterKey || filteredMessages.isEmpty || store.isExportingSocketMessages)
          .help("导出当前显示的筛选结果；包含原始消息内容，请妥善保存。")
      }.font(.system(size: 11)).buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 5)
      Divider()
  }

  @ViewBuilder private var messageSplit: some View {
      VSplitView {
        SocketMessageTable(rows: rows, selectedID: $selectedID, followLatest: $followLatest,
          messages: messages, onCompare: { comparison = $0 })
          .frame(minHeight: 100)
          .overlay {
            if rows.isEmpty {
              Text(filtering ? "正在搜索…" : messages.isEmpty
                ? (flow.webSocket?.state == "open" ? "等待双向 \(flow.socketProtocolName) 消息…" : "此连接未保留消息") : "没有匹配的消息")
                .font(.callout).foregroundStyle(.secondary).allowsHitTesting(false)
            }
          }
        VStack(spacing: 0) {
          if let selected { SocketMessageDetail(message: selected).id(selected.id) }
          else { Text("选择一条消息查看文本、JSON、二进制或 MQTT 解析内容")
            .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }.frame(minHeight: 210, maxHeight: .infinity, alignment: .top)
      }
  }

}

private struct SocketMessageRow: Identifiable, Sendable, Equatable {
  let id: String
  let direction: String
  let time: String
  let kind: String
  let size: String
  let summary: String

  static func make(_ messages: [SocketMessage], cached: [String: Self]) -> [SocketMessageRow] {
    return messages.compactMap { message in
      guard !Task.isCancelled else { return nil }
      if let existing = cached[message.id] { return existing }
      let packets = message.mqtt ?? []
      let mqttText = SocketMessagesReading.searchText(message)
      let summary = packets.isEmpty ? message.text ?? "二进制消息" : mqttText
      let timestamp = message.timestamp.isFinite ? message.timestamp : 0
      return SocketMessageRow(id: message.id, direction: message.fromClient ? "↑ 发送" : "↓ 接收",
        time: Date(timeIntervalSince1970: timestamp).formatted(.dateTime.hour().minute().second().secondFraction(.fractional(3))),
        kind: packets.isEmpty ? message.kind == "text" ? "文本" : "二进制" : "MQTT · " + packets.map(\.packetType).joined(separator: ", "),
        size: ByteCountFormatter.string(fromByteCount: Int64(message.byteCount), countStyle: .file),
        summary: TextPreview.make(summary, maxBytes: 512, lineBytes: 512, maxLines: 1).text)
    }
  }
}

private struct SocketMessageDetail: View {
  @EnvironmentObject private var store: AppStore
  let message: SocketMessage
  @State private var representation: SocketPayloadPresentation.Format
  @State private var packetIndex = 0
  @State private var displayedText = ""
  @State private var preparing = false
  @State private var formatNotice: String?
  @State private var syntaxJSON = false
  @State private var preparedSourceID: String?

  init(message: SocketMessage) {
    self.message = message
    let initialText = message.mqtt?.first.map { $0.payloadText } ?? message.text
    _representation = State(initialValue: SocketPayloadPresentation.defaultFormat(text: initialText))
  }
  private var packets: [MQTTPacket] { message.mqtt ?? [] }
  private var packet: MQTTPacket? { packets.indices.contains(packetIndex) ? packets[packetIndex] : nil }
  private var payloadText: String? { packet?.payloadText ?? (packet == nil ? message.text : nil) }
  private var payloadBase64: String? { packet?.payloadBase64 ?? (packet == nil ? message.base64 : nil) }
  private var payloadData: Data { payloadText.map { Data($0.utf8) } ?? payloadBase64.flatMap { Data(base64Encoded: $0) } ?? Data() }
  private var sourceID: String { message.id + ":\(packetIndex):\(representation.rawValue)" }
  private var metadata: [InspectorRow] {
    guard let packet else { return [] }
    return [
      InspectorRow(id: "type", name: "MQTT 包类型", value: packet.packetType),
      InspectorRow(id: "topic", name: "Topic", value: packet.topic ?? "—"),
      InspectorRow(id: "topics", name: "订阅 / 取消订阅", value: packet.topics?.joined(separator: "\n") ?? "—"),
      InspectorRow(id: "qos", name: "QoS", value: packet.qos.map(String.init) ?? "—"),
      InspectorRow(id: "packetID", name: "Packet ID", value: packet.packetID.map(String.init) ?? "—"),
    ]
  }
  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Text(message.fromClient ? "发送消息" : "接收消息").fontWeight(.medium)
        if !packets.isEmpty {
          Picker("MQTT 包", selection: $packetIndex) {
            Text("原始消息").tag(-1)
            ForEach(packets.indices, id: \.self) { index in Text("\(index + 1) · \(packets[index].packetType)").tag(index) }
          }.labelsHidden().frame(maxWidth: 170)
        }
        Picker("显示格式", selection: $representation) {
          Text("文本").tag(SocketPayloadPresentation.Format.text)
          Text("JSON").tag(SocketPayloadPresentation.Format.json)
          Text("Hex").tag(SocketPayloadPresentation.Format.hex)
        }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 180)
        Spacer(minLength: 4)
        Menu("复制") {
          Button(payloadText == nil ? "复制原始字节 Base64" : "复制原文") {
            store.copy(payloadText ?? payloadData.base64EncodedString())
          }.disabled(payloadData.isEmpty)
          Button("复制当前显示") { store.copy(displayedText) }
            .disabled(preparing || preparedSourceID != sourceID || displayedText.isEmpty)
        }.fixedSize()
        Button("保存内容…") { savePayload() }.disabled(store.isSavingBody || payloadData.isEmpty)
      }.font(.system(size: 11)).buttonStyle(.borderless).padding(.horizontal, 8).padding(.vertical, 5).background(.bar)
      if message.truncated {
        Text("消息超过捕获上限，仅展示和保存已保留的前缀。")
          .font(.caption).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading).padding(5)
      }
      if let error = packet?.error {
        Text("MQTT 解析提示：" + error).font(.caption).foregroundStyle(.orange)
          .frame(maxWidth: .infinity, alignment: .leading).padding(5)
      }
      if !metadata.isEmpty {
        InspectorKeyValueTable(rows: metadata).frame(minHeight: 54, idealHeight: 110, maxHeight: 110)
      }
      if !preparing, preparedSourceID == sourceID, let formatNotice {
        Text(formatNotice).font(.caption).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading).padding(5)
      }
      Divider()
      Group {
        if preparing || preparedSourceID != sourceID { ProgressView("正在准备消息…").frame(maxWidth: .infinity, maxHeight: .infinity) }
        else { InspectorTextPane(text: displayedText, syntaxJSON: syntaxJSON, sourceID: sourceID, allowsFullContent: true) }
      }.frame(minHeight: 72)
    }
    .onChange(of: packetIndex) { _, _ in
      representation = SocketPayloadPresentation.defaultFormat(text: payloadText)
    }
    .task(id: sourceID) {
      let text = payloadText
      let data = payloadData
      let format = representation
      preparing = true
      let capturedSourceID = sourceID
      let worker = Task.detached(priority: .utility) { SocketPayloadPresentation.prepare(text: text, data: data, format: format) }
      let value = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
      guard !Task.isCancelled else { return }
      displayedText = value.text
      formatNotice = value.notice
      syntaxJSON = value.syntaxJSON
      preparedSourceID = capturedSourceID
      preparing = false
    }
  }
  private func savePayload() {
    let data = payloadData
    let body = CapturedBody(text: payloadText, base64: payloadText == nil ? data.base64EncodedString() : nil,
      byteCount: packet == nil ? message.byteCount : data.count, truncated: message.truncated,
      mimeType: payloadText == nil ? "application/octet-stream" : "text/plain")
    store.saveBody(body)
  }
}

/// Keep selection-driven focus and layout updates from scrolling a different row into view.
private final class MessageClipView: NSClipView {
  var readingY: CGFloat?

  override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
    var bounds = proposed
    if let readingY { bounds.origin.y = readingY }
    return super.constrainBoundsRect(bounds)
  }
}

private final class MessageTableView: NSTableView {
  private var clip: MessageClipView? { enclosingScrollView?.contentView as? MessageClipView }
  var menuForRow: ((Int) -> NSMenu?)?

  override func menu(for event: NSEvent) -> NSMenu? {
    menuForRow?(row(at: convert(event.locationInWindow, from: nil)))
  }

  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let r = row(at: point), c = column(at: point)
    if r >= 0 {
      clip?.readingY = clip?.bounds.minY
      if c >= 0, let field = view(atColumn: c, row: r, makeIfNecessary: false) as? NSTextField {
        selectRowIndexes([r], byExtendingSelection: false)
        field.mouseDown(with: event)
        return
      }
    }
    super.mouseDown(with: event)
  }

  override func keyDown(with event: NSEvent) {
    clip?.readingY = nil
    super.keyDown(with: event)
  }
}

private final class MessageScrollView: NSScrollView {
  override func scrollWheel(with event: NSEvent) {
    (contentView as? MessageClipView)?.readingY = nil
    super.scrollWheel(with: event)
  }
}

private final class MessageScroller: NSScroller {
  override func mouseDown(with event: NSEvent) {
    if let scroll = enclosingScrollView ?? superview as? NSScrollView {
      (scroll.contentView as? MessageClipView)?.readingY = nil
    }
    super.mouseDown(with: event)
  }
}

/// Native table scrolling follows messages without changing the inspector selection.
private struct SocketMessageTable: NSViewRepresentable {
  let rows: [SocketMessageRow]
  @Binding var selectedID: String?
  @Binding var followLatest: Bool
  let messages: [SocketMessage]
  let onCompare: (MQTTComparisonSelection) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(self) }
  func makeNSView(context: Context) -> NSScrollView {
    let scroll = MessageScrollView()
    scroll.contentView = MessageClipView()
    scroll.verticalScroller = MessageScroller()
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = true
    let table = MessageTableView()
    table.menuForRow = { [weak coordinator = context.coordinator] index in coordinator?.menu(for: index) }
    table.delegate = context.coordinator
    table.dataSource = context.coordinator
    table.allowsEmptySelection = true
    table.usesAlternatingRowBackgroundColors = true
    table.rowHeight = 23
    table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    for (id, title, width) in [("direction", "方向", 64.0), ("time", "时间", 105.0),
      ("kind", "类型", 100.0), ("size", "大小", 70.0), ("summary", "内容 / Topic", 350.0)] {
      let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
      column.title = title; column.width = width; column.minWidth = 40
      table.addTableColumn(column)
    }
    table.autosaveName = "StarRaft.MessageColumns"
    table.autosaveTableColumns = true
    scroll.documentView = table
    context.coordinator.observe(scroll)
    return scroll
  }
  func updateNSView(_ scroll: NSScrollView, context: Context) {
    let coordinator = context.coordinator
    coordinator.parent = self
    guard let table = scroll.documentView as? NSTableView else { return }
    let previous = coordinator.rows
    let changed = previous != rows
    let justEnabled = followLatest && !coordinator.wasFollowing
    coordinator.wasFollowing = followLatest

    coordinator.updating = true
    defer { coordinator.updating = false }
    if changed {
      let appended = rows.count > previous.count && rows.starts(with: previous)
      let clip = scroll.contentView
      let top = table.rows(in: table.visibleRect).location
      let anchor = previous.indices.contains(top) ? previous[top].id : nil
      let offset = anchor == nil ? 0 : clip.bounds.minY - table.rect(ofRow: top).minY
      coordinator.rows = rows
      if appended {
        // Existing visible cells retain their selection and scroll position.
        table.noteNumberOfRowsChanged()
      } else {
        (clip as? MessageClipView)?.readingY = nil
        table.reloadData()
        if !followLatest, let anchor, let index = rows.firstIndex(where: { $0.id == anchor }) {
          var bounds = clip.bounds
          bounds.origin.y = table.rect(ofRow: index).minY + offset
          clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
          scroll.reflectScrolledClipView(clip)
        }
      }
    }
    let selection = selectedID.flatMap { id in rows.firstIndex { $0.id == id } } ?? -1
    if table.selectedRow != selection {
      if selection < 0 { table.deselectAll(nil) }
      else { table.selectRowIndexes(IndexSet(integer: selection), byExtendingSelection: false) }
    }
    if followLatest && !rows.isEmpty && (justEnabled || previous.last?.id != rows.last?.id) {
      (scroll.contentView as? MessageClipView)?.readingY = nil
      table.scrollRowToVisible(rows.count - 1)
    }
  }
  static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
    NotificationCenter.default.removeObserver(coordinator)
  }
  final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var parent: SocketMessageTable
    var rows: [SocketMessageRow] = []
    var updating = false
    var wasFollowing = false
    var previousScrollY: CGFloat = 0
    init(_ parent: SocketMessageTable) { self.parent = parent }
    func menu(for row: Int) -> NSMenu? {
      guard rows.indices.contains(row),
        let message = parent.messages.first(where: { $0.id == rows[row].id }),
        let packets = message.mqtt else { return nil }
      let menu = NSMenu()
      let publishIndices = packets.indices.filter { packets[$0].packetType == "PUBLISH" }
      for index in publishIndices {
        let action = "对比同 Topic 的上一条消息…"
        let title = publishIndices.count == 1 ? action : "包 \(index + 1) · \(InspectorPreview.text(packets[index].topic ?? "")) · \(action)"
        let item = NSMenuItem(title: title, action: #selector(comparePublish(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = MQTTComparisonSelection(messages: parent.messages, current: message, packetIndex: index)
        menu.addItem(item)
      }
      return menu.items.isEmpty ? nil : menu
    }

    @objc private func comparePublish(_ sender: NSMenuItem) {
      if let selection = sender.representedObject as? MQTTComparisonSelection { parent.onCompare(selection) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
      guard rows.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
      let message = rows[row]
      let value: String
      switch id {
      case "direction": value = message.direction
      case "time": value = message.time
      case "kind": value = message.kind
      case "size": value = message.size
      default: value = message.summary
      }
      let field = NSTextField(labelWithString: value)
      field.isSelectable = true
      field.font = .systemFont(ofSize: 11)
      field.lineBreakMode = .byTruncatingTail
      field.toolTip = value
      return field
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
      guard !updating, let table = notification.object as? NSTableView else { return }
      let index = table.selectedRow
      let id = rows.indices.contains(index) ? rows[index].id : nil
      if id != nil, index < rows.count - 1, parent.followLatest { parent.followLatest = false }
      if parent.selectedID != id { parent.selectedID = id }
    }
    func observe(_ scroll: NSScrollView) {
      NotificationCenter.default.addObserver(self, selector: #selector(startScroll(_:)),
        name: NSScrollView.willStartLiveScrollNotification, object: scroll)
      NotificationCenter.default.addObserver(self, selector: #selector(didScroll(_:)),
        name: NSScrollView.didLiveScrollNotification, object: scroll)
    }
    @objc private func startScroll(_ note: Notification) {
      guard let scroll = note.object as? NSScrollView else { return }
      (scroll.contentView as? MessageClipView)?.readingY = nil
      previousScrollY = scroll.contentView.bounds.minY
    }
    @objc private func didScroll(_ note: Notification) {
      guard !updating, let scroll = note.object as? NSScrollView else { return }
      let y = scroll.contentView.bounds.minY
      if y < previousScrollY - 0.5, parent.followLatest { parent.followLatest = false }
      previousScrollY = y
    }
  }
}
