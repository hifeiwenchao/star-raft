import CaptureCore
import SwiftUI

struct FlowDetail: View {
  @EnvironmentObject var store: AppStore
  let flow: CaptureFlow
  @Binding var tab: Int
  @State private var showDiagnostics = false
  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 4) {
        inspectorTab("概览", value: 0).help("Overview")
        inspectorTab("内容", value: 1).help("Contents")
        if flow.webSocket != nil {
          inspectorTab("消息", value: 2).help("WebSocket / MQTT messages")
        }
        Spacer(minLength: 8)
        Menu("重发") {
          Button("编辑并重发…") { store.prepareReplay(flow) }
          Button("原样重发") { store.repeatRequest(flow) }
        }.fixedSize().disabled(store.state != .running || store.isReplayingRequest || flow.webSocket != nil)
          .help("通过当前代理发送新的 HTTP 请求，应用当前映射、断点和弱网规则")
        Button("复制 cURL") { store.copy(FlowActions.curlCommand(for: flow)) }
          .help("复制原始请求的 cURL 命令")
        CaptureAnnotationButton(flow: flow)
        if flow.webSocket != nil || flow.socketDiagnostics != nil {
          Button("连接诊断") { showDiagnostics = true }
            .popover(isPresented: $showDiagnostics) { SocketDiagnosticsView(flow: flow) }
        }
        Menu("更多") {
          Button("从响应创建 Mock…") { store.createMock(from: flow.id) }
          if flow.mappedURL != nil {
            Button("原始请求地址") { store.copy(flow.url) }
            Button("最终转发地址") { store.copy(flow.effectiveURL) }
            Button("最终转发请求 cURL") { store.copy(FlowActions.curlCommand(for: flow, useMappedURL: true)) }
          } else { Button("复制 URL") { store.copy(flow.url) } }
        }.fixedSize().help("复制地址或最终转发请求")
      }.font(.system(size: 12)).buttonStyle(.borderless)
        .padding(.horizontal, 8).padding(.vertical, 5).background(.bar)
      HStack(spacing: 12) {
        Text(flow.method).font(.system(size: 11, weight: .semibold, design: .monospaced))
          .padding(.horizontal, 6).padding(.vertical, 3)
          .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
        Label(statusText, systemImage: flow.error != nil ? "exclamationmark.circle.fill" : flow.webSocket?.state == "open" ? "network" : flow.endedAt == nil ? "clock" : "checkmark.circle.fill")
          .foregroundStyle(statusColor)
        Spacer(minLength: 4)
        Label(durationText, systemImage: "timer").help("从请求开始到响应结束的耗时")
        Label(ByteCountFormatter.string(fromByteCount: Int64(flow.responseBody?.byteCount ?? 0), countStyle: .file), systemImage: "arrow.down")
          .help("响应正文大小")
      }.font(.system(size: 11)).padding(.horizontal, 10).padding(.vertical, 7)
      Divider()
      if tab == 0 {
        InspectorOverview(flow: flow)
      } else if tab == 2, flow.webSocket != nil {
        SocketMessagesView(flow: flow).id(flow.id)
      } else {
        InspectorContents(flow: flow)
      }
      Divider()
      Text(verbatim: InspectorPreview.text(flow.effectiveURL)).lineLimit(1)
        .font(.system(size: 11)).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 4).background(.bar)
        .help(flow.url == flow.effectiveURL ? flow.url : "原始：\(flow.url)\n转发：\(flow.effectiveURL)")
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
      .onChange(of: flow.id) { _, _ in if tab == 2, flow.webSocket == nil { tab = 0 } }
  }

  private var statusText: String {
    if flow.error != nil { return "请求失败" }
    if let socket = flow.webSocket { return socket.state == "open" ? "WebSocket 已连接" : "WebSocket 已关闭" }
    if let code = flow.statusCode { return "\(code) \(flow.reason ?? "")" }
    return flow.endedAt == nil ? "等待响应" : "已完成"
  }
  private var statusColor: Color {
    if flow.error != nil || (flow.statusCode ?? 0) >= 400 { return .red }
    if flow.endedAt == nil { return .secondary }
    return .green
  }
  private var durationText: String {
    guard let end = flow.endedAt else { return "接收中" }
    let value = max(0, end - flow.startedAt) * 1000
    return value.isFinite ? String(format: "%.1f ms", value) : "—"
  }

  private func inspectorTab(_ title: String, value: Int) -> some View {
    Button { tab = value } label: {
      Text(title).fontWeight(tab == value ? .semibold : .regular)
        .padding(.horizontal, 12).padding(.vertical, 3)
        .background(tab == value ? Color.primary.opacity(0.16) : .clear,
          in: RoundedRectangle(cornerRadius: 4))
    }
  }
}

private struct InspectorOverview: View {
  let flow: CaptureFlow
  private func row(_ name: String, _ value: String) -> InspectorRow {
    InspectorRow(id: name, name: name, value: value)
  }
  private var rows: [InspectorRow] {
    let request = flow.requestBody
    let response = flow.responseBody
    return [
      row("地址 · Address", ""),
      row("原始 URL", flow.url),
      row("转发至 · Mapped To", flow.mappedURL ?? "—"),
      row("连接 · Connection", ""),
      row("状态 · Status", flow.error != nil ? "失败" : flow.endedAt == nil ? "接收中" : "已完成"),
      row("错误 · Error", flow.error ?? "—"),
      row("状态码 · Code", flow.statusCode.map { "\($0) \(flow.reason ?? "")" } ?? "—"),
      row("Protocol", flow.httpVersion),
      row("Method", flow.method),
      row("Scheme", flow.scheme.uppercased()),
      row("Host", flow.host),
      row("Port", "\(flow.port)"),
      row("Content-Type", response?.mimeType ?? "—"),
      row("Request Content-Type", request?.mimeType ?? "—"),
      row("Connection", flow.responseHeaders.first { $0.name.lowercased() == "connection" }?.value ?? "—"),
      row("时间 · Timing", ""),
      row("    Request Start Time", date(flow.startedAt)),
      row("    Response End Time", flow.endedAt.map(date) ?? "—"),
      row("    Duration", flow.endedAt.map { String(format: "%.1f ms", max(0, $0 - flow.startedAt) * 1000) } ?? "接收中"),
      row("大小 · Size", ""),
      row("    Request Body", size(request?.byteCount)),
      row("    Response Body", size(response?.byteCount)),
      row("    Request Body (wire)", size(request?.wireByteCount)),
      row("    Response Body (wire)", size(response?.wireByteCount)),
      row("    Retained Request Body", retained(request)),
      row("    Retained Response Body", retained(response)),
    ]
  }
  var body: some View { InspectorKeyValueTable(rows: rows) }
  private func date(_ timestamp: Double) -> String {
    guard timestamp.isFinite else { return "—" }
    return Date(timeIntervalSince1970: timestamp).formatted(date: .numeric, time: .standard)
  }
  private func size(_ count: Int?) -> String {
    guard let count else { return "—" }
    return ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file) + " (\(count) bytes)"
  }
  private func retained(_ body: CapturedBody?) -> String {
    guard let body else { return "—" }
    let count = body.text?.utf8.count ?? body.base64.flatMap { Data(base64Encoded: $0)?.count } ?? 0
    return size(count) + (body.truncated ? " · 不完整" : "")
  }
}
