import CaptureCore
import SwiftUI
import UniformTypeIdentifiers

struct MQTTWorkbench: View {
  struct Entry: Identifiable {
    struct ID: Hashable { let flow: String, message: String, index: Int }
    let id: ID
    let number: Int
    let message: SocketMessage
    let packet: Int
    var value: MQTTPacket {
      if packet == -1 { return MQTTPacket(packetType: "WS", payloadText: message.text) }
      return message.mqtt![packet]
    }
    var topic: String { value.topic ?? value.topics?.joined(separator: ", ") ?? "" }
  }
  struct Branch: Identifiable {
    let id: String
    let title: String
    var children: [Branch]?
    static func tree(_ topics: [ArraySlice<Substring>], prefix: String = "", depth: Int = 0) -> [Branch] {
      guard depth < 32 else { return [] }
      let groups = Dictionary(grouping: topics.filter { !$0.isEmpty }) { String($0.first!) }
      return groups.keys.sorted().map { name in
        let path = prefix + name
        let group = groups[name] ?? []
        let nested = tree(group.map { $0.dropFirst() }, prefix: path + "/", depth: depth + 1)
        return Branch(id: path, title: "\(name.isEmpty ? "∅" : name)  \(group.count)", children: nested.isEmpty ? nil : nested)
      }
    }
  }
  @State private var messages: [SocketMessage] = []
  @State private var allConnections = false
  @State private var threshold = ""
  @State private var paused = false
  @State private var subscriptions = false
  @State private var starred: Set<String> = []
  @State private var topicInfo: [String: String] = [:]
  let flowID: String
  var webSocketText = false
  @EnvironmentObject var store: AppStore
  private struct FrameID: Hashable { let connection: String, message: String }
  @State private var edits: [FrameID: CaptureAnnotation] = [:]
  @State private var favorites = false
  @State private var grouping = ""
  @State private var grouped: [String: Int] = [:]
  @State private var groupKeys: [Entry.ID: String] = [:]
  @State private var chosenGroup = ""
  @State private var note = ""
  private func mark(_ row: Entry) -> CaptureAnnotation {
    edits[FrameID(connection: row.id.flow, message: row.message.id)] ?? row.message.annotation ?? CaptureAnnotation()
  }
  @Environment(\.dismiss) var dismiss
  @State private var rows: [Entry] = []
  @State private var tree: [Branch] = []
  @State private var topic = ""
  @State private var field = ""
  @State private var onlyPublish = true
  @State private var hidePing = true
  @State private var selected = Set<Entry.ID>()
  @State private var comparison: MQTTComparisonSelection?
  @State private var history: [Entry.ID: String] = [:]
  @State private var warning = ""
  private var filtered: [Entry] {
    rows.filter { row in
      (!favorites || mark(row).isFavorite) && (chosenGroup.isEmpty || groupKeys[row.id] == chosenGroup) &&
      (webSocketText || (subscriptions ? row.value.packetType.contains("SUB") : !onlyPublish || row.value.packetType == "PUBLISH")) &&
      (!hidePing || !row.value.packetType.hasPrefix("PING")) &&
      (topic.isEmpty || (row.value.topics ?? [row.topic]).contains { CaptureQuery.matchesTopic($0, filter: topic) })
    }
  }
  var body: some View {
    let visible = filtered
    let choices = visible.filter { selected.contains($0.id) }
    VStack {
      HStack {
        Text(webSocketText ? "WebSocket · 实时" : "MQTT · 实时").font(.headline)
        Toggle("所有连接", isOn: $allConnections).disabled(paused)
        Toggle("冻结", isOn: $paused)
        Text("\(visible.count) / \(rows.count) 个报文").foregroundStyle(.secondary)
        Spacer()
        Button("导出 JSON") { export(visible, csv: false) }
        Button("导出 CSV") { export(visible, csv: true) }
        Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      HStack {
        if !webSocketText { TextField("Topic，如 device/+/status", text: $topic) }
        TextField("字段历史，如 data.0.score", text: $field)
        if !webSocketText {
          Toggle("订阅记录", isOn: $subscriptions)
          Toggle("仅 PUBLISH", isOn: $onlyPublish).disabled(subscriptions)
          Toggle("隐藏心跳", isOn: $hidePing)
        }
      }
      HStack {
        TextField("按业务 ID 聚合，如 data.id", text: $grouping)
        Menu(chosenGroup.isEmpty ? "全部业务 ID" : String(chosenGroup.prefix(40))) {
          Button("全部") { chosenGroup = "" }
          ForEach(grouped.keys.sorted().prefix(300), id: \.self) { key in
            Button("\(key) (\(grouped[key] ?? 0))") { chosenGroup = key }
          }
        }.frame(maxWidth: 260).help("显示前 300 个业务 ID")
        Toggle("仅收藏", isOn: $favorites)
      }
      if !field.isEmpty { trend(visible) }
      HSplitView {
        if !webSocketText { topicList }
        Table(visible, selection: $selected) {
          TableColumn("序号") { row in Text((mark(row).isFavorite ? "★ " : "") + String(row.number)) }.width(64)
          TableColumn("时间") { row in Text(Date(timeIntervalSince1970: row.message.timestamp), format: .dateTime.hour().minute().second().secondFraction(.fractional(3))) }.width(112)
          TableColumn("报文") { row in Text((row.message.fromClient ? "↑ " : "↓ ") + row.value.packetType) }.width(110)
          TableColumn(webSocketText ? "连接" : "Topic") { row in Text(verbatim: webSocketText ? row.id.flow : row.topic).help(row.id.flow) }
          TableColumn(field.isEmpty ? "负载" : field) { row in
            Text(verbatim: field.isEmpty ? String((row.value.payloadText ?? row.value.payloadBase64 ?? "").prefix(256)) : history[row.id] ?? "—").lineLimit(1)
          }
        }.frame(minWidth: 540)
      }
      if choices.count == 1, let row = choices.first {
        ScrollView {
          Text(verbatim: row.topic + "\n" + (row.value.payloadText ?? row.value.payloadBase64 ?? row.value.packetType))
            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: 60)
        annotationBar(row).id(row.id)
      }
      HStack {
        Text(warning.isEmpty ? (webSocketText ? "仅追踪文本帧中的 JSON 字段" : "按住 ⌘ 选择任意两条 PUBLISH，以较早一条为基准。") : warning).font(.caption)
        Spacer()
        if !webSocketText { Button("对比所选报文") {
          guard choices.count == 2 else { return }
          let a = choices[0], b = choices[1]
          comparison = .init(messages: messages, current: b.message, packetIndex: b.packet, baseline: a.message, baselineIndex: a.packet)
        }.disabled(choices.count != 2 || choices.contains { $0.value.packetType != "PUBLISH" }) }
      }
    }.padding().frame(minWidth: 840, idealWidth: 1000, minHeight: 490)
    .sheet(item: $comparison) { MQTTComparisonView(selection: $0) }
    .onChange(of: grouping) { _, _ in chosenGroup = "" }
    .task(id: AnalysisKey(path: field, grouping: grouping, all: allConnections, frozen: paused)) {
      let path = field, group = grouping, plain = webSocketText
      do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
      var previous: [(String, [SocketMessage])] = []
      while !Task.isCancelled {
        let source = paused && !rows.isEmpty ? [] : store.flows.compactMap { flow -> (String, [SocketMessage])? in
          guard allConnections || flow.id == flowID, let frames = flow.socketMessages else { return nil }
          return (flow.id, frames)
        }
        let frozen = paused && !rows.isEmpty
        if frozen || !source.elementsEqual(previous, by: { $0.0 == $1.0 && $0.1 == $1.1 }) || previous.isEmpty {
          let saved = frozen ? rows : []
          let worker = Task.detached(priority: .utility) { Self.analyze(source, saved: saved, path: path, group: group, plain: plain) }
          let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
          guard !Task.isCancelled else { return }
          previous = source
          if !frozen { messages = source.flatMap { $0.1 } }
          rows = result.rows; tree = result.tree; history = result.history; topicInfo = result.info
          groupKeys = result.keys; grouped = result.groups
          selected.formIntersection(rows.map(\.id))
          if !edits.isEmpty {
            let retained = Set(rows.map { FrameID(connection: $0.id.flow, message: $0.message.id) })
            edits = edits.filter { retained.contains($0.key) }
          }
        }
        if paused { return }
        do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
      }
    }
  }

  private var topicList: some View {
    List {
      Button("全部 Topic") { topic = "" }
      if !topic.isEmpty {
        Button(starred.contains(topic) ? "移除常用 Topic" : "收藏当前 Topic") {
          if !starred.insert(topic).inserted { starred.remove(topic) }
        }
      }
      ForEach(starred.sorted(), id: \.self) { name in Button("★ " + name) { topic = name } }
      OutlineGroup(tree, children: \.children) { node in
        Button(node.title) { topic = node.id + (node.children == nil ? "" : "/#") }
          .buttonStyle(.plain).help(topicInfo[node.id] ?? node.id)
      }
    }.frame(minWidth: 160, idealWidth: 220)
  }

  private struct AnalysisKey: Equatable { let path: String, grouping: String, all: Bool, frozen: Bool }
  private struct Analysis {
    var rows: [Entry] = [], tree: [Branch] = []
    var keys: [Entry.ID: String] = [:], history: [Entry.ID: String] = [:]
    var groups: [String: Int] = [:], info: [String: String] = [:]
  }
  nonisolated private static func analyze(_ source: [(String, [SocketMessage])], saved: [Entry], path: String, group: String, plain: Bool) -> Analysis {
    var result = Analysis()
    var frames = source.flatMap { id, messages in messages.map { (id, $0) } }
    if source.count > 1 { frames.sort { $0.1.timestamp < $1.1.timestamp } }
    result.rows = saved
    for (id, frame) in frames {
      if plain {
        guard frame.text != nil, frame.mqtt?.isEmpty != false else { continue }
        result.rows.append(Entry(id: .init(flow: id, message: frame.id, index: -1), number: result.rows.count+1, message: frame, packet: -1))
        continue
      }
      for i in (frame.mqtt ?? []).indices {
        result.rows.append(Entry(id: .init(flow: id, message: frame.id, index: i), number: result.rows.count+1, message: frame, packet: i))
      }
    }
    var bytes: [String: Int] = [:]
    for row in result.rows {
      if Task.isCancelled { return Analysis() }
      if let name = row.value.topic {
        let text = row.value.payloadText ?? row.value.payloadBase64 ?? ""
        bytes[name, default: 0] += row.value.payloadText?.utf8.count ?? (row.value.payloadBase64.flatMap { Data(base64Encoded: $0)?.count } ?? 0)
        result.info[name] = "\(name) · 已捕获负载 \(bytes[name]!) B\n最新：\(text.prefix(200))"
      }
      guard let text = row.value.payloadText else { continue }
      if !path.isEmpty, let value = CaptureQuery.field(text, path: path) { result.history[row.id] = String(value.prefix(512)) }
      if !group.isEmpty, let key = CaptureQuery.field(text, path: group), key.utf8.count <= 256 {
        result.keys[row.id] = key; result.groups[key, default: 0] += 1
      }
    }
    result.tree = Branch.tree(result.rows.compactMap { $0.value.topic?.split(separator: "/", omittingEmptySubsequences: false)[...] })
    return result
  }

  private func trend(_ visible: [Entry]) -> some View {
    let values = visible.reversed().compactMap { history[$0.id] }.prefix(60).reversed()
    let numbers = values.compactMap { Double($0) }.filter(\.isFinite)
    let latest = values.last ?? "—"
    let alert = Double(threshold).map { limit in Double(latest).map { $0 >= limit } ?? false } ?? false
    return HStack {
      Text("上次 \(values.dropLast().last ?? "—") → 当前 \(latest)").lineLimit(1).textSelection(.enabled)
      Sparkline(values: numbers).frame(width: 160, height: 28)
      TextField("数值告警 ≥", text: $threshold).frame(width: 110)
      if alert { Label("达到阈值", systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
    }
  }

  private func annotationBar(_ row: Entry) -> some View {
    HStack {
      Button(mark(row).isFavorite ? "取消收藏" : "收藏消息") { saveMark(row, toggle: true) }
      TextField("本条消息备注（同一帧共享）", text: $note)
      Button("保存备注") { saveMark(row, toggle: false) }.disabled(note.utf8.count > CaptureAnnotation.maximumNoteBytes)
    }.onAppear { note = mark(row).note }
  }

  private func saveMark(_ row: Entry, toggle: Bool) {
    var value = mark(row)
    if toggle { value.isFavorite.toggle() } else { value.note = note }
    if store.markMessage(row.message.id, flowID: row.id.flow, annotation: value) {
      edits[FrameID(connection: row.id.flow, message: row.message.id)] = value
      warning = "已更新消息标记，保存会话后可恢复。"
    } else { warning = "消息已移出列表、会话忙或剩余容量不足。" }
  }

  private func export(_ entries: [Entry], csv: Bool) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [csv ? .commaSeparatedText : .json]
    panel.nameFieldStringValue = csv ? "mqtt.csv" : "mqtt.json"
    panel.message = "导出匹配的原始报文，可能包含敏感数据。"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    let values = history, keys = groupKeys
    Task {
      do {
        try await Task.detached {
          struct Record: Encodable { let timestamp: Double; let fromClient: Bool; let packet: MQTTPacket }
          func quote(_ s: String) -> String {
            let guardPrefix = s.first.map { "=+-@\t\r\n".contains($0) } == true ? "'" : ""
            return "\"" + guardPrefix + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
          }
          let data: Data
          if csv {
            var lines = ["timestamp,direction,type,topic,text,base64,connection,businessID,field"]
            for row in entries {
              let fields = [String(row.message.timestamp), row.message.fromClient ? "out" : "in", row.value.packetType, row.topic, row.value.payloadText ?? "", row.value.payloadBase64 ?? "", row.id.flow, keys[row.id] ?? "", values[row.id] ?? ""]
              lines.append(fields.map(quote).joined(separator: ","))
            }
            data = Data(lines.joined(separator: "\r\n").utf8)
          } else {
            data = try JSONEncoder().encode(entries.map { Record(timestamp: $0.message.timestamp, fromClient: $0.message.fromClient, packet: $0.value) })
          }
          try data.write(to: url, options: .atomic)
        }.value
        warning = "已导出 \(entries.count) 个报文"
      } catch { warning = error.localizedDescription }
    }
  }
}
