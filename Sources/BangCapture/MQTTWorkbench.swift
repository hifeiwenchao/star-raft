import CaptureCore
import SwiftUI
import UniformTypeIdentifiers

struct MQTTWorkbench: View {
  struct Entry: Identifiable {
    let id: Int
    let message: SocketMessage
    let packet: Int
    var value: MQTTPacket { message.mqtt![packet] }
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
  let messages: [SocketMessage]
  @Environment(\.dismiss) var dismiss
  @State private var rows: [Entry] = []
  @State private var tree: [Branch] = []
  @State private var topic = ""
  @State private var field = ""
  @State private var onlyPublish = true
  @State private var hidePing = true
  @State private var selected = Set<Int>()
  @State private var comparison: MQTTComparisonSelection?
  @State private var history: [Int: String] = [:]
  @State private var warning = ""
  private var filtered: [Entry] {
    rows.filter { row in
      (!onlyPublish || row.value.packetType == "PUBLISH") &&
      (!hidePing || !row.value.packetType.hasPrefix("PING")) &&
      (topic.isEmpty || CaptureQuery.matchesTopic(row.topic, filter: topic))
    }
  }
  var body: some View {
    let visible = filtered
    let choices = visible.filter { selected.contains($0.id) }
    VStack {
      HStack {
        Text("MQTT · 消息快照").font(.headline)
        Text("\(visible.count) / \(rows.count) 个报文").foregroundStyle(.secondary)
        Spacer()
        Button("导出 JSON") { export(visible, csv: false) }
        Button("导出 CSV") { export(visible, csv: true) }
        Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      HStack {
        TextField("Topic，如 device/+/status", text: $topic)
        TextField("字段历史，如 data.0.score", text: $field)
        Toggle("仅 PUBLISH", isOn: $onlyPublish)
        Toggle("隐藏心跳", isOn: $hidePing)
      }
      HSplitView {
        List {
          Button("全部 Topic") { topic = "" }
          OutlineGroup(tree, children: \.children) { node in
            Button(node.title) { topic = node.id + (node.children == nil ? "" : "/#") }
              .buttonStyle(.plain).help(node.id)
          }
        }.frame(minWidth: 160, idealWidth: 220)
        Table(visible, selection: $selected) {
          TableColumn("序号") { row in Text("\(row.id + 1)") }.width(48)
          TableColumn("时间") { row in Text(Date(timeIntervalSince1970: row.message.timestamp), format: .dateTime.hour().minute().second().secondFraction(.fractional(3))) }.width(112)
          TableColumn("报文") { row in Text((row.message.fromClient ? "↑ " : "↓ ") + row.value.packetType) }.width(110)
          TableColumn("Topic", value: \.topic)
          TableColumn(field.isEmpty ? "负载" : field) { row in
            Text(verbatim: field.isEmpty ? String((row.value.payloadText ?? row.value.payloadBase64 ?? "").prefix(256)) : history[row.id] ?? "—").lineLimit(1)
          }
        }.frame(minWidth: 540)
      }
      HStack {
        Text(warning.isEmpty ? "按住 ⌘ 选择任意两条 PUBLISH，以较早一条为基准。" : warning).font(.caption)
        Spacer()
        Button("对比所选报文") {
          guard choices.count == 2 else { return }
          let a = choices[0], b = choices[1]
          comparison = .init(messages: messages, current: b.message, packetIndex: b.packet, baseline: a.message, baselineIndex: a.packet)
        }.disabled(choices.count != 2 || choices.contains { $0.value.packetType != "PUBLISH" })
      }
    }.padding().frame(minWidth: 840, idealWidth: 1000, minHeight: 490)
    .sheet(item: $comparison) { MQTTComparisonView(selection: $0) }
    .task {
      let snapshot = messages
      let result = await Task.detached {
        var entries: [Entry] = []
        for message in snapshot {
          for i in (message.mqtt ?? []).indices { entries.append(Entry(id: entries.count, message: message, packet: i)) }
        }
        let topics = entries.compactMap { $0.value.topic?.split(separator: "/", omittingEmptySubsequences: false)[...] }
        return (entries, Branch.tree(topics))
      }.value
      rows = result.0
      tree = result.1
    }
    .task(id: "\(rows.count):\(field)") {
      history = [:]
      guard !field.isEmpty else { return }
      do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
      let path = field, entries = rows
      let worker = Task.detached {
        var values: [Int: String] = [:]
        for row in entries {
          if Task.isCancelled { break }
          if let text = row.value.payloadText, let value = CaptureQuery.field(text, path: path) { values[row.id] = String(value.prefix(512)) }
        }
        return values
      }
      let values = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
      if !Task.isCancelled { history = values }
    }
  }

  private func export(_ entries: [Entry], csv: Bool) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [csv ? .commaSeparatedText : .json]
    panel.nameFieldStringValue = csv ? "mqtt.csv" : "mqtt.json"
    panel.message = "导出匹配的原始报文，可能包含敏感数据。"
    guard panel.runModal() == .OK, let url = panel.url else { return }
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
            var lines = ["timestamp,direction,type,topic,text,base64"]
            for row in entries {
              let fields = [String(row.message.timestamp), row.message.fromClient ? "out" : "in", row.value.packetType, row.topic, row.value.payloadText ?? "", row.value.payloadBase64 ?? ""]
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
