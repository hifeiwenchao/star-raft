import CaptureCore
import SwiftUI

/// Freeze both ends of the comparison while capture continues or the list rolls over.
struct MQTTComparisonSelection: Identifiable {
  let id = UUID()
  let messages: [SocketMessage]
  let current: SocketMessage
  let packetIndex: Int
  var baseline: SocketMessage? = nil
  var baselineIndex = 0
}

struct MQTTComparisonView: View {
  let selection: MQTTComparisonSelection
  @Environment(\.dismiss) private var dismiss
  @State private var businessIDPath = ""
  @State private var ignored = ""
  @State private var comparison: MQTTComparison?
  @State private var notice: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("MQTT 消息对比").font(.headline)
        Spacer()
        Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      if let topic = selection.current.mqtt?[selection.packetIndex].topic {
        Text(verbatim: topic).font(.system(.body, design: .monospaced))
          .lineLimit(1).truncationMode(.middle).help(topic).textSelection(.enabled)
      }
      HStack(spacing: 12) {
        LabeledContent("业务 ID 路径") {
          TextField("可选，如 data.matchId", text: $businessIDPath).labelsHidden().disabled(selection.baseline != nil)
            .help("填写后按同一 Topic 和业务 ID 查找上一条消息")
        }
        LabeledContent("忽略字段") {
          TextField("如 timestamp, updatedAt", text: $ignored).labelsHidden()
            .help("在各层 JSON 对象中忽略这些字段，以逗号分隔")
        }
      }.font(.callout)
      Divider()
      if let comparison {
        let diff = comparison.comparison
        HStack(spacing: 16) {
          Text("基准：\(label(comparison.previousMessage, index: comparison.previousPacketIndex))")
          Text("当前：\(label(selection.current, index: selection.packetIndex))")
          Spacer()
          if !diff.differences.isEmpty { Text("\(diff.differences.count) 项差异") }
        }.font(.caption).foregroundStyle(.secondary)
        if diff.incompleteBody { Text("负载未完整保留，仅比较已捕获的内容。").font(.caption).foregroundStyle(.orange) }
        if diff.limited { Text("差异数量或 JSON 深度已达上限，仅展示部分结果。").font(.caption).foregroundStyle(.orange) }
        if diff.differences.isEmpty {
          ContentUnavailableView("已比较内容无差异", systemImage: "equal")
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
              ForEach(diff.differences.indices, id: \.self) { index in
                let item = diff.differences[index]
                HStack(alignment: .firstTextBaseline) {
                  Text(item.before == nil ? "新增" : item.after == nil ? "删除" : "修改").font(.caption.bold())
                  Text(verbatim: item.field).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
                if let before = item.before { valueLine("−", value: before, color: .red) }
                if let after = item.after { valueLine("+", value: after, color: .green) }
                Divider()
              }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      } else if let notice {
        ContentUnavailableView { Label("无法对比", systemImage: "arrow.left.arrow.right") }
          description: { Text(notice) }
      } else {
        ProgressView("正在对比消息…").frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.padding(16).frame(minWidth: 650, idealWidth: 760, minHeight: 400, idealHeight: 490)
    .task(id: [businessIDPath, ignored]) {
      comparison = nil
      notice = nil
      do {
        try await Task.sleep(for: .milliseconds(150))
        let keys = ignored.components(separatedBy: CharacterSet(charactersIn: ",，"))
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let result = try await MQTTComparison.compare(messages: selection.messages, messageID: selection.current.id,
          packetIndex: selection.packetIndex, businessIDPath: businessIDPath, ignoring: Set(keys), baseline: selection.baseline, baselineIndex: selection.baselineIndex)
        if !Task.isCancelled { comparison = result }
      } catch {
        if !Task.isCancelled { notice = error.localizedDescription }
      }
    }
  }

  private func label(_ message: SocketMessage, index: Int) -> String {
    let time = Date(timeIntervalSince1970: message.timestamp.isFinite ? message.timestamp : 0)
      .formatted(.dateTime.hour().minute().second().secondFraction(.fractional(3)))
    let packet = (message.mqtt?.count ?? 0) > 1 ? " · 包 \(index + 1)" : ""
    return "\(time) · \(message.fromClient ? "发送" : "接收")\(packet)"
  }

  private func valueLine(_ prefix: String, value: String, color: Color) -> some View {
    HStack(alignment: .firstTextBaseline) {
      Text(verbatim: prefix).foregroundStyle(color)
      Text(verbatim: value.isEmpty ? "（空字符串）" : value).textSelection(.enabled)
    }.font(.system(.callout, design: .monospaced))
  }
}
