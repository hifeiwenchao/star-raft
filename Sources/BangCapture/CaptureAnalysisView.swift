import CaptureCore
import SwiftUI

struct CaptureAnalysisView: View {
  let flows: [CaptureFlow]
  let onSelect: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var tab = "请求对比"
  @State private var original: String?
  @State private var comparison: String?

  init(flows: [CaptureFlow], selectedID: String?, onSelect: @escaping (String) -> Void) {
    self.flows = flows
    self.onSelect = onSelect
    let first = flows.first(where: { $0.id == selectedID }) ?? flows.last
    _original = State(initialValue: first?.id)
    let second = flows.last(where: { $0.id != first?.id && $0.url == first?.url }) ??
      flows.last(where: { $0.id != first?.id })
    _comparison = State(initialValue: second?.id)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("会话分析").font(.headline)
        Text("打开时的 \(flows.count) 条请求").font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      Picker("分析工具", selection: $tab) {
        ForEach(["请求对比", "正文搜索", "接口统计", "请求瀑布图"], id: \.self) { Text($0) }
      }.pickerStyle(.segmented).labelsHidden()
      switch tab {
      case "请求对比": ComparisonPane(flows: flows, original: $original, comparison: $comparison)
      case "请求瀑布图": RequestTimeline(flows: flows, onSelect: onSelect)
      case "正文搜索": BodySearchPane(flows: flows, onSelect: onSelect)
      default: StatisticsPane(flows: flows, onSelect: onSelect)
      }
    }.padding(16).frame(minWidth: 700, idealWidth: 820, minHeight: 440, idealHeight: 540)
  }
}

private struct ComparisonPane: View {
  let flows: [CaptureFlow]
  @Binding var original: String?
  @Binding var comparison: String?
  @State private var ignore = ""
  @State private var result: CaptureComparison?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      AnalysisFlowPicker(title: "基准", flows: flows, selection: $original)
      AnalysisFlowPicker(title: "对照", flows: flows, selection: $comparison)
      TextField("忽略的 JSON 字段，例如 timestamp, requestId", text: $ignore)
      if flows.count < 2 {
        ContentUnavailableView("需要两条请求", systemImage: "arrow.left.arrow.right")
      } else if original == comparison {
        ContentUnavailableView("请选择两条不同的请求", systemImage: "arrow.left.arrow.right")
      } else if let result {
        if result.limited || result.incompleteBody {
          Text([result.incompleteBody ? "部分正文未完整保留，仅比较捕获内容。" : "",
            result.limited ? "差异过多或 JSON 过于复杂，仅展示部分结果。" : ""].joined())
            .font(.caption).foregroundStyle(.secondary)
        }
        if result.differences.isEmpty {
          ContentUnavailableView("已比较内容无差异", systemImage: "equal")
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
              ForEach(result.differences.indices, id: \.self) { index in
                let row = result.differences[index]
                Text(row.field).font(.caption.bold()).foregroundStyle(.secondary).textSelection(.enabled)
                if let old = row.before { differenceLine("−", value: old, color: .red) }
                if let new = row.after { differenceLine("+", value: new, color: .green) }
                Divider()
              }
            }
          }
        }
      } else {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      Spacer(minLength: 0)
    }.task(id: [original, comparison, ignore]) {
      result = nil
      guard let left = flows.first(where: { $0.id == original }),
        let right = flows.first(where: { $0.id == comparison }), left.id != right.id else { return }
      do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
      let keys = ignore.components(separatedBy: CharacterSet(charactersIn: ",，"))
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      let updated = await CaptureComparison.compare(left, right, ignoring: Set(keys.filter { !$0.isEmpty }))
      if !Task.isCancelled { result = updated }
    }
  }

  private func differenceLine(_ symbol: String, value: String, color: Color) -> some View {
    HStack(alignment: .firstTextBaseline) {
      Text(symbol).foregroundStyle(color).accessibilityLabel(symbol == "+" ? "对照" : "基准")
      Text(value.isEmpty ? "（空字符串）" : value).textSelection(.enabled)
    }.font(.system(.body, design: .monospaced))
  }
}

private struct AnalysisFlowPicker: View {
  let title: String
  let flows: [CaptureFlow]
  @Binding var selection: String?
  @State private var picking = false
  @State private var search = ""

  var body: some View {
    let chosen = flows.first { $0.id == selection }
    HStack {
      Text(title).foregroundStyle(.secondary)
      Button {
        search = ""
        picking.toggle()
      } label: {
        HStack {
          Text(chosen.map(description) ?? "选择请求").lineLimit(1).truncationMode(.middle)
          Spacer()
          Image(systemName: "chevron.up.chevron.down").font(.caption)
        }
      }.popover(isPresented: $picking) {
        VStack {
          TextField("筛选 URL、方法或状态码", text: $search)
          List(flows.reversed().filter {
            search.isEmpty || $0.effectiveURL.localizedCaseInsensitiveContains(search) ||
              $0.method.localizedCaseInsensitiveContains(search) || String($0.statusCode ?? 0).contains(search)
          }) { flow in
            Button {
              selection = flow.id
              picking = false
            } label: {
              Text(description(flow)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).help(flow.effectiveURL)
          }
        }.padding(10).frame(width: 500, height: 280)
      }
    }
  }

  private func description(_ flow: CaptureFlow) -> String {
    let time = Date(timeIntervalSince1970: flow.startedAt).formatted(date: .omitted, time: .standard)
    return "\(time)  \(flow.statusCode.map(String.init) ?? "—")  \(flow.method)  \(flow.effectiveURL)  · \(flow.id.prefix(8))"
  }
}

private struct BodySearchPane: View {
  let flows: [CaptureFlow]
  let onSelect: (String) -> Void
  @State private var query = ""
  @State private var hits = [BodySearchHit]()
  private func highlighted(_ snippet: String) -> AttributedString {
    var label = AttributedString(snippet)
    if !query.isEmpty, let range = label.range(of: query, options: .caseInsensitive) {
      label[range].backgroundColor = .yellow
      label[range].foregroundColor = .black
    }
    return label
  }
  @State private var searching = false

  var body: some View {
    VStack(alignment: .leading) {
      TextField("搜索所有已保留的请求和响应文本", text: $query)
      if query.isEmpty {
        ContentUnavailableView("输入正文关键字", systemImage: "text.magnifyingglass")
      } else if searching {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if hits.isEmpty {
        ContentUnavailableView("未找到匹配正文", systemImage: "magnifyingglass")
      } else {
        Text("\(hits.count) 处正文命中，每处显示首个匹配").font(.caption).foregroundStyle(.secondary)
        List(hits) { hit in
          Button {
            onSelect(hit.flowID)
          } label: {
            VStack(alignment: .leading, spacing: 3) {
              Text(hit.endpoint).lineLimit(1).truncationMode(.middle)
              Text(highlighted((hit.response ? "响应 · " : "请求 · ") + hit.snippet)).lineLimit(2)
                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
          }.buttonStyle(.plain).help("查看这条请求")
        }
      }
    }.task(id: query) {
      hits = []
      searching = !query.isEmpty
      guard !query.isEmpty else { return }
      do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
      let updated = await CaptureAnalysis.search(query, flows: flows)
      guard !Task.isCancelled else { return }
      hits = updated
      searching = false
    }
  }
}

private struct StatisticsPane: View {
  let flows: [CaptureFlow]
  let onSelect: (String) -> Void
  @State private var grouping = AnalysisGrouping.endpoint
  @State private var order = "最慢耗时"
  @State private var rows = [EndpointStatistics]()

  private var sortedRows: [EndpointStatistics] {
    func score(_ row: EndpointStatistics) -> Double {
      switch order {
      case "频次": return Double(row.count)
      case "错误率": return row.failureRate
      case "流量": return Double(row.bodyBytes)
      default: return row.maximumDuration ?? -1
      }
    }
    return rows.sorted { a, b in score(a) == score(b) ? a.id < b.id : score(a) > score(b) }
  }

  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        Picker("分组", selection: $grouping) {
          ForEach(AnalysisGrouping.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.frame(width: 160)
        Picker("排序", selection: $order) {
          ForEach(["最慢耗时", "频次", "错误率", "流量"], id: \.self) { Text($0) }
        }.frame(width: 170)
      }
      Table(sortedRows) {
        TableColumn("名称") { row in Text(row.id).lineLimit(1).truncationMode(.middle).help(row.id) }
        TableColumn("次数") { row in Text("\(row.count)") }.width(40)
        TableColumn("错误率") { row in Text(row.failureRate.formatted(.percent.precision(.fractionLength(1)))) }.width(60)
        TableColumn("平均") { row in Text(duration(row.averageDuration)) }.width(65)
        TableColumn("最慢") { row in
          if let id = row.slowestFlowID {
            Button(duration(row.maximumDuration)) { onSelect(id) }.buttonStyle(.link).help("查看最慢请求")
          } else { Text("—") }
        }.width(65)
        TableColumn("正文流量") { row in Text(ByteCountFormatter.string(fromByteCount: row.bodyBytes, countStyle: .file)) }
          .width(70)
      }
      Text("耗时仅统计已结束的 HTTP 请求。点击最慢耗时可打开对应请求。").font(.caption).foregroundStyle(.secondary)
    }.task(id: grouping) {
      rows = []
      let values = await CaptureAnalysis.statistics(flows, grouping: grouping)
      if !Task.isCancelled { rows = values }
    }
  }

  private func duration(_ seconds: Double?) -> String {
    guard let seconds else { return "—" }
    return seconds < 1 ? String(format: "%.0f ms", seconds * 1000) : String(format: "%.2f s", seconds)
  }
}
