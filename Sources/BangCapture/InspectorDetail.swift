import CaptureCore
import SwiftUI

struct FlowDetail: View {
  let flow: CaptureFlow
  @Binding var tab: Int
  @Environment(\.openWindow) private var openWindow
  var detached = false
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
        if !detached {
          Button("独立窗口") { openWindow(id: "request", value: flow.id) }
        }
        if !flow.isNativeMQTT && (flow.webSocket != nil || flow.socketDiagnostics != nil) {
          Button("连接诊断") { showDiagnostics = true }
            .popover(isPresented: $showDiagnostics) { SocketDiagnosticsView(flow: flow) }
        }
      }.font(.system(size: 12)).buttonStyle(.borderless)
        .padding(.horizontal, 8).padding(.vertical, 5).background(.bar)
      HStack(spacing: 12) {
        Text(flow.method).font(.system(size: 11, weight: .semibold, design: .monospaced))
          .padding(.horizontal, 6).padding(.vertical, 3)
          .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
        Label(statusText, systemImage: statusSymbol)
          .foregroundStyle(statusColor)
        Spacer(minLength: 4)
        if let hits = flow.ruleHits, !hits.isEmpty {
          Text(hits.joined(separator: " · ")).foregroundStyle(.orange).lineLimit(1)
        }
        Label(flow.durationText, systemImage: "timer").help("从请求开始到响应结束或连接关闭的耗时")
        Label(bodySize(flow.observedResponseBytes), systemImage: "arrow.down")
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
      if tab != 0 {
        Divider()
        Text(verbatim: InspectorPreview.text(flow.effectiveURL)).lineLimit(1)
          .font(.system(size: 11)).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 8).padding(.vertical, 4).background(.bar)
          .help(flow.url == flow.effectiveURL ? flow.url : "原始：\(flow.url)\n转发：\(flow.effectiveURL)")
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
      .textSelection(.enabled)
      .onChange(of: flow.id) { _, _ in if tab == 2, flow.webSocket == nil { tab = 0 } }
  }

  private var statusText: String {
    if flow.error != nil { return "请求失败" }
    if let code = flow.statusCode, code >= 400 { return [String(code), flow.reason].compactMap { $0 }.joined(separator: " ") }
    if RequestVisualState(flow: flow) == .interrupted { return flow.captureEndReason?.description ?? "记录中断" }
    if let socket = flow.webSocket { return flow.socketProtocolName + (socket.state == "open" ? " 已连接" : " 已关闭") }
    if let code = flow.statusCode { return "\(code) \(flow.reason ?? "")" }
    return flow.observedEnd == nil ? "等待响应" : "已完成"
  }
  private var statusSymbol: String {
    switch RequestVisualState(flow: flow) {
    case .failed: return "exclamationmark.triangle.fill"
    case .interrupted: return "stop.circle"
    case .receiving: return flow.webSocket?.state == "open" ? "network" : "clock"
    case .complete: return "checkmark.circle.fill"
    }
  }
  private var statusColor: Color {
    switch RequestVisualState(flow: flow) {
    case .failed: return .red
    case .receiving: return .secondary
    case .complete: return .green
    case .interrupted: return .orange
    }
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

private func bodySize(_ count: Int?) -> String {
  guard let count else { return "—" }
  return count == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
}

private struct InspectorOverview: View {
  let flow: CaptureFlow
  @EnvironmentObject private var store: AppStore
  @State private var connectionExpanded = true
  @State private var timingExpanded = true
  @State private var sizeExpanded = true

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 10) {
        field("原始 URL", flow.url)
        if flow.effectiveURL != flow.url { field("转发至", flow.effectiveURL) }
        if let error = flow.error { field("错误", error, color: .red) }
        if let reason = flow.captureEndReason { field("录制状态", reason.description, color: .orange) }
        Divider()
        DisclosureGroup("连接信息", isExpanded: $connectionExpanded) {
          if connectionExpanded {
            field("协议", flow.httpVersion)
            field("请求方法", flow.method)
            field("Scheme", flow.scheme)
            field("主机", flow.host)
            field("端口", String(flow.port))
            field("请求类型", flow.requestBody?.mimeType ?? "—")
            field("响应类型", flow.responseBody?.mimeType ?? "—")
            field("Connection", flow.responseHeaders.first { $0.name.lowercased() == "connection" }?.value ?? "—")
          }
        }
        DisclosureGroup("详细计时", isExpanded: $timingExpanded) {
          if timingExpanded {
            field("请求开始", date(flow.startedAt))
            field(flow.webSocket == nil ? "响应结束" : "连接关闭", flow.observedEnd.map(date) ?? "—")
          }
        }
        DisclosureGroup("传输大小", isExpanded: $sizeExpanded) {
          if sizeExpanded {
            field("请求正文", size(flow.requestBody?.byteCount))
            field("响应正文", size(flow.observedResponseBytes))
            field("请求传输大小", size(flow.requestBody?.wireByteCount))
            field("响应传输大小", size(flow.responseBody?.wireByteCount))
            field("已保留请求正文", retained(flow.requestBody))
            field("已保留响应正文", retained(flow.responseBody))
          }
        }
      }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
    }.font(.system(size: 12))
  }

  private func field(_ name: String, _ value: String, color: Color = .primary) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(name).foregroundStyle(.secondary).frame(width: 100, alignment: .leading)
      Text(verbatim: InspectorPreview.text(value)).foregroundStyle(color)
        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
    }.contextMenu {
      Button("复制完整值") { store.copy(value) }
      Button("复制名称") { store.copy(name) }
    }
  }
  private func date(_ timestamp: Double) -> String {
    guard timestamp.isFinite else { return "—" }
    return Date(timeIntervalSince1970: timestamp).formatted(date: .numeric, time: .standard)
  }
  private func size(_ count: Int?) -> String {
    guard let count, count > 0 else { return bodySize(count) }
    return bodySize(count) + " (\(count) bytes)"
  }
  private func retained(_ body: CapturedBody?) -> String {
    guard let body else { return "—" }
    let count = body.text?.utf8.count ?? body.base64.flatMap { Data(base64Encoded: $0)?.count } ?? 0
    return size(count) + (body.truncated ? " · 不完整" : "")
  }
}
