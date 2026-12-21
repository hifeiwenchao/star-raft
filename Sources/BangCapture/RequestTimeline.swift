import CaptureCore
import SwiftUI

struct RequestTimeline: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  let flows: [CaptureFlow]
  let onSelect: (String) -> Void
  @State private var selected = Set<String>()
  @State private var deleting = false
  @State private var slow = false
  @AppStorage("timelineColumns") private var columns: TableColumnCustomization<CaptureFlow>
  var body: some View {
    let start = flows.map(\.startedAt).min() ?? 0
    let end = flows.map { $0.observedEnd ?? $0.startedAt }.max() ?? start
    let visible = slow ? flows.filter { ($0.observedEnd ?? $0.startedAt) - $0.startedAt >= 1 } : flows
    VStack {
      HStack {
        Toggle("仅 ≥ 1 秒", isOn: $slow).onChange(of: slow) { _, _ in selected = [] }
        Text("已选 \(selected.count) / \(visible.count)").foregroundStyle(.secondary)
        Spacer()
        Button("定位") { if let id = selected.first { onSelect(id) } }.disabled(selected.count != 1)
        Button("导出完整 HAR…") {
          let snapshot = visible.filter { selected.contains($0.id) }
          dismiss()
          store.exportHAR(redactSensitive: false, selection: snapshot)
        }.disabled(selected.isEmpty || store.isExporting)
        Button("删除…", role: .destructive) { deleting = true }.disabled(selected.isEmpty || store.isSessionBusy)
      }
      Table(visible, selection: $selected, columnCustomization: $columns) {
        TableColumn("方法", value: \.method).width(65).customizationID("method")
        TableColumn("状态") { flow in
          Text(flow.statusCode.map(String.init) ?? (flow.error == nil ? "—" : "失败"))
            .foregroundStyle(flow.error != nil || (flow.statusCode ?? 0) >= 400 ? Color.red : Color.primary)
        }.width(55).customizationID("status")
        TableColumn("地址", value: \.effectiveURL).customizationID("url")
        TableColumn("规则") { flow in Text((flow.ruleHits ?? []).joined(separator: " · ")) }.width(78).customizationID("rules")
        TableColumn("请求") { flow in Text(bytes(flow.requestBody)) }.width(72).customizationID("up")
        TableColumn("响应") { flow in Text(bytes(flow.responseBody)) }.width(72).customizationID("down")
        TableColumn("耗时") { flow in
          if let last = flow.observedEnd {
            let ms = max(0, (last - flow.startedAt) * 1000)
            Text(String(format: "%.0f ms", ms)).foregroundStyle(ms >= 1000 ? Color.orange : Color.primary)
          } else { Text("—") }
        }.width(85).customizationID("time")
        TableColumn("时间线") { flow in
          GeometryReader { area in
            let span = max(0.001, end - start)
            let width = area.size.width
            let seconds = max(0, (flow.observedEnd ?? flow.startedAt) - flow.startedAt)
            Capsule().fill(seconds >= 1 ? Color.orange : Color.accentColor)
              .frame(width: max(2, width * seconds / span), height: 7)
              .offset(x: max(0, width - 2) * (flow.startedAt - start) / span, y: 6)
          }.clipped()
        }.width(min: 100, ideal: 190).customizationID("timeline")
      }.tableStyle(.inset(alternatesRowBackgrounds: true))
    }.alert("删除选中的 \(selected.count) 条记录？", isPresented: $deleting) {
      Button("删除", role: .destructive) { store.removeRequests(selected); dismiss() }
      Button("取消", role: .cancel) {}
    } message: { Text("活跃连接会保留。其余选中记录和收藏将被删除，此操作无法撤销。") }
  }
  private func bytes(_ body: CapturedBody?) -> String {
    guard let body else { return "—" }
    return ByteCountFormatter.string(fromByteCount: Int64(body.wireByteCount ?? body.byteCount), countStyle: .file)
  }
}
