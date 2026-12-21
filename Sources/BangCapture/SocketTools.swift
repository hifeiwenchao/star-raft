import SwiftUI
import CaptureCore

struct SocketDiagnosticsView: View {
  let flow: CaptureFlow
  private func time(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "未记录" }
    return Date(timeIntervalSince1970: value).formatted(.dateTime.hour().minute().second().secondFraction(.fractional(3)))
  }
  var body: some View {
    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
      row("客户端接入代理", time(flow.socketDiagnostics?.clientConnected))
      row("客户端 TLS 建立", time(flow.socketDiagnostics?.clientTLS))
      row("上游 TCP 建立", time(flow.socketDiagnostics?.serverConnected))
      row("上游 TLS 建立", time(flow.socketDiagnostics?.serverTLS))
      row("握手响应", flow.statusCode.map { "HTTP " + String($0) + " · " + time(flow.socketDiagnostics?.responseAt) } ?? "未收到")
      row("子协议", flow.webSocket?.subprotocol ?? "—")
      row("最后一条保留消息", time(flow.socketMessages?.last?.timestamp))
      row("关闭时间", time(flow.webSocket?.endedAt))
      if let code = flow.webSocket?.closeCode { row("关闭代码", String(code)) }
      if let reason = flow.webSocket?.closeReason ?? flow.error ?? flow.captureEndReason?.description { row("原因", reason) }
    }.font(.callout).padding().frame(minWidth: 300).textSelection(.enabled)
  }
  private func row(_ title: String, _ value: String) -> some View {
    GridRow { Text(title).foregroundStyle(.secondary); Text(verbatim: value) }
  }
}

struct SocketResendEditor: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  let flowID: String
  let message: SocketMessage
  @State private var value: String
  @State private var error: String?
  init(flowID: String, message: SocketMessage) {
    self.flowID = flowID
    self.message = message
    _value = State(initialValue: message.kind == "text" ? message.text ?? "" : message.base64 ?? "")
  }
  private var payload: Data? {
    guard value.utf8.count <= SocketMessage.maximumBase64Bytes else { return nil }
    return message.kind == "text" ? Data(value.utf8) : Data(base64Encoded: value)
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(message.kind == "text" ? "重发文本消息" : "重发二进制消息（Base64）").font(.headline)
      TextEditor(text: $value).font(.body.monospaced()).border(.secondary.opacity(0.35))
      if let error { Text(error).foregroundStyle(.red) }
      HStack {
        Text(payload.map { "\($0.count) / \(SocketMessage.maximumBytes) 字节" } ?? "格式或长度无效").foregroundStyle(.secondary)
        Spacer()
        Button("取消") { dismiss() }
        Button("发送到服务器") {
          guard let payload else { return }
          do {
            try store.resendSocketMessage(flowID: flowID, kind: message.kind, data: payload)
            dismiss()
          } catch { self.error = error.localizedDescription }
        }.disabled(store.state != .running || (payload?.count ?? Int.max) > SocketMessage.maximumBytes
          || store.flows.first(where: { $0.id == flowID })?.webSocket?.state != "open")
      }
    }.padding().frame(width: 540, height: 300)
  }
}
