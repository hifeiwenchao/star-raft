import CaptureCore
import SwiftUI

@MainActor final class Recording: ObservableObject {
  @Published var enabled = false {
    didSet {
      if enabled { error = "" }
      else { queue.async { [journal] in try? journal.close() } }
    }
  }
  @Published var topic = ""
  @Published var error = ""
  let journal: SocketJournal
  private let queue = DispatchQueue(label: "StarRaft.journal", qos: .utility)
  private let slots = DispatchSemaphore(value: 128)
  init(directory: URL) { journal = SocketJournal(directory: directory) }
  func submit(_ record: SocketJournal.Record) {
    guard enabled, record.matches(topic) else { return }
    guard slots.wait(timeout: .now()) == .success else {
      error = "磁盘队列已满，已停止录制，最后一条消息未写入。"
      enabled = false
      return
    }
    queue.async { [journal, slots, weak self] in
      defer { slots.signal() }
      do { try journal.append(record) }
      catch {
        DispatchQueue.main.async { [weak self] in
          self?.enabled = false
          self?.error = "录制失败：" + error.localizedDescription
        }
      }
    }
  }
  func finish() { queue.sync { try? journal.close() } }
}

struct RecordingStatus: View {
  @ObservedObject var recording: Recording
  let open: () -> Void
  var body: some View {
    if recording.enabled || !recording.error.isEmpty {
      Button(action: open) {
        Image(systemName: recording.enabled ? "record.circle.fill" : "exclamationmark.triangle.fill")
          .foregroundStyle(recording.enabled ? Color.red : .orange)
      }.help(recording.enabled ? "正在录制长连接到磁盘" : recording.error)
    }
  }
}

struct RecordingPanel: View {
  @ObservedObject var recording: Recording
  @Environment(\.dismiss) var dismiss
  @State private var files: [URL] = []
  @State private var file: URL?
  @State private var offsets: [UInt64] = [0]
  @State private var next: UInt64?
  @State private var text = ""
  @State private var revision = 0
  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        Toggle("录制长连接到磁盘", isOn: $recording.enabled)
        TextField("全部消息，或输入 MQTT Topic（支持 + 和 #）", text: $recording.topic).disabled(recording.enabled)
        Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      Text("原始消息以明文保存。每小时或 100 MiB 分卷，最多 2 GiB，创建新卷时清理超过 7 天的文件。Topic 命中时保存整帧。")
        .font(.caption).foregroundStyle(.secondary)
      if !recording.error.isEmpty { Text(recording.error).foregroundStyle(.red) }
      HStack {
        Picker("历史", selection: $file) {
          Text("选择分卷").tag(nil as URL?)
          ForEach(files, id: \.self) { url in Text(url.lastPathComponent).tag(Optional(url)) }
        }.onChange(of: file) { _, _ in offsets = [0]; revision += 1 }
        Button("刷新") { refresh() }
        Button("打开目录") { NSWorkspace.shared.open(recording.journal.directory) }.disabled(files.isEmpty)
      }
      InspectorTextPane(text: text, sourceID: String(revision))
      HStack {
        Button("上一页") { offsets.removeLast(); revision += 1 }.disabled(offsets.count < 2)
        Text("第 \(offsets.count) 页")
        Button("下一页") { if let next { offsets.append(next); revision += 1 } }.disabled(next == nil)
      }
    }.padding().frame(width: 800, height: 540).onAppear { refresh() }
    .task(id: revision) {
      next = nil; text = ""
      guard let file, let offset = offsets.last else { return }
      do {
        let result = try await Task.detached {
          let page = try SocketJournal.page(file, offset: offset)
          let encoder = JSONEncoder()
          encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
          return (String(decoding: try encoder.encode(page.records), as: UTF8.self), page.next)
        }.value
        if !Task.isCancelled { text = result.0; next = result.1 }
      } catch { if !Task.isCancelled { text = error.localizedDescription } }
    }
  }
  private func refresh() {
    do {
      files = try SocketJournal.files(in: recording.journal.directory)
      if !files.contains(where: { $0 == file }) { file = files.first }
      revision += 1
    } catch { recording.error = error.localizedDescription }
  }
}

struct TrafficLabel: View {
  let traffic: SocketTraffic
  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { time in
      let samples = traffic.series(ending: Int(time.date.timeIntervalSince1970) - 1)
      let current = samples.last!
      HStack {
        Text("\(current.count) 条/s · \(size(current.bytes))/s")
        Sparkline(values: samples.map { Double($0.count) }).frame(width: 82, height: 18)
      }.help("最近 60 秒 · 累计 \(traffic.count) 条 / \(size(traffic.bytes)) · 峰值 \(traffic.peak) 条/s / \(size(traffic.peakBytes))/s")
    }
  }
  private func size(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }
}

struct Sparkline: View {
  let values: [Double]
  var body: some View {
    Canvas { context, size in
      guard let low = values.min(), let high = values.max(), (high-low).isFinite else { return }
      var path = Path()
      for (i, value) in values.enumerated() {
        let ratio = high == low ? 0.5 : (value-low)/(high-low)
        let point = CGPoint(x: size.width * Double(i) / Double(max(1, values.count-1)), y: 1 + (size.height-2) * (1-ratio))
        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
      }
      context.stroke(path, with: .color(.accentColor), lineWidth: 1.5)
    }
  }
}
