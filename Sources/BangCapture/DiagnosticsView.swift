import SwiftUI

struct DiagnosticsView: View {
  let port: Int
  let certificateDirectory: URL
  let engineRunning: Bool
  var onInstall: (() -> Void)? = nil
  @StateObject private var diagnostics = CaptureDiagnostics()

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label("本机抓包自检", systemImage: "stethoscope").font(.headline)
        Spacer()
        if diagnostics.checking { ProgressView().controlSize(.small) }
        Button("重新检查") { Task { await check() } }.disabled(diagnostics.checking)
      }
      row("CA 证书", diagnostics.certificateStatus)
      row("HTTPS 信任", diagnostics.trustStatus)
      row("代理连接", diagnostics.connectionStatus)
      row("系统代理", diagnostics.proxyStatus)
      if let onInstall { Button("本机 HTTPS 证书与安装…", action: onInstall) }
      Text("自检只读取状态和连接本机端口，不修改系统代理或证书信任。系统代理关闭时显示未接入是正常的。")
        .font(.caption).foregroundStyle(.secondary)
    }.frame(maxWidth: .infinity, alignment: .leading)
      .task(id: "\(port)-\(engineRunning)") { await check() }
  }
  private func row(_ title: String, _ value: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Text(title).font(.callout.weight(.medium)).frame(width: 76, alignment: .leading)
      Text(value).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
  private func check() async {
    await diagnostics.check(port: port, certificateDirectory: certificateDirectory, engineRunning: engineRunning)
  }
}
