import CaptureCore
import SwiftUI

struct LocalCertificateGuide: View {
  let directory: URL
  let copy: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var certificate: LocalCaptureCA?
  @State private var isTrusted = false
  @State private var isChecking = false
  @State private var isInstalling = false
  @State private var showConfirmation = false
  @State private var failure: String?

  static var systemName: String {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Label("本机 HTTPS 证书", systemImage: "checkmark.shield").font(.title2.bold())
        Spacer()
        Button("完成") { dismiss() }.disabled(isInstalling)
      }
      Text("普通 HTTP 无需证书。调试 HTTPS 前，请核对这台 Mac 上星舟生成的证书。")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      GroupBox {
        VStack(alignment: .leading, spacing: 10) {
          if isInstalling || isChecking {
            HStack {
              ProgressView().controlSize(.small)
              Text(isInstalling ? "请在 macOS 授权窗口中完成验证…" : "正在检查本机 CA…")
            }
          } else if let failure {
            Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
              .fixedSize(horizontal: false, vertical: true)
          } else if isTrusted {
            Label("当前 CA 已受信任，无需重复安装", systemImage: "checkmark.circle.fill")
              .foregroundStyle(.green)
          } else if certificate != nil {
            Label("当前 CA 尚未通过 HTTPS 信任检查", systemImage: "lock.open")
          }
          if let certificate {
            Text("mitmproxy  ·  SHA-256 指纹").font(.callout.weight(.medium))
            Text(displayFingerprint(certificate)).font(.system(.callout, design: .monospaced))
              .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
          }
          HStack {
            if certificate != nil && !isTrusted {
              Button("安装并信任 HTTPS 证书…") { showConfirmation = true }
                .buttonStyle(.borderedProminent).disabled(isChecking || isInstalling || failure != nil)
            }
            Button("重新检查") { Task { await check() } }.disabled(isChecking || isInstalling)
          }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
      }
      if isTrusted {
        Text("回到「这台 Mac」开启「抓取本机请求」，再重启需要调试的浏览器或应用。")
      } else if certificate != nil {
        Text("确认后，星舟会将公钥证书添加到登录钥匙串，仅为当前用户设置 SSL/TLS 信任。密码或 Touch ID 验证由 macOS 处理。")
          .fixedSize(horizontal: false, vertical: true)
      }
      Text("信任后，持有对应私钥的代理可以读取经过它的 HTTPS 流量。请妥善保管私钥，只调试获授权的流量。关闭抓包不会撤销信任。")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if let certificate {
        Divider()
        HStack {
          Button("复制 SHA-256 指纹") { copy(certificate.fingerprint) }
          Button("复制证书路径") { copy(directory.appendingPathComponent("mitmproxy-ca-cert.cer").path) }
        }
      }
    }
    .padding(22).frame(width: 550).fixedSize(horizontal: false, vertical: true)
    .interactiveDismissDisabled(isInstalling)
    .task { await check() }
    .alert("信任本机的 mitmproxy 证书？", isPresented: $showConfirmation, presenting: certificate) { ca in
      Button("取消", role: .cancel) {}
      Button("安装并信任") {
        guard !isInstalling else { return }
        isInstalling = true
        Task { await install(ca) }
      }
    } message: { ca in
      Text("此操作会更改当前用户的 SSL/TLS 信任设置，允许使用此 CA 的代理解密 HTTPS 流量。\n\nSHA-256\n\(displayFingerprint(ca))")
    }
  }

  private func displayFingerprint(_ ca: LocalCaptureCA) -> String {
    let bytes = ca.fingerprint.split(separator: ":")
    return bytes.prefix(16).joined(separator: ":") + "\n" + bytes.suffix(16).joined(separator: ":")
  }

  @MainActor private func check() async {
    guard !isChecking, !isInstalling else { return }
    isChecking = true
    defer { isChecking = false }
    failure = nil
    let folder = directory
    do {
      let result = try await Task.detached(priority: .userInitiated) {
        let ca = try LocalCaptureCA.read(from: folder)
        return (ca, try ca.isTrustedForHTTPS())
      }.value
      certificate = result.0
      isTrusted = result.1
    } catch {
      certificate = nil
      isTrusted = false
      failure = error.localizedDescription
    }
  }

  @MainActor private func install(_ approved: LocalCaptureCA) async {
    defer { isInstalling = false }
    let folder = directory
    do {
      try await Task.detached(priority: .userInitiated) {
        try approved.installForCurrentUser(from: folder)
      }.value
      isTrusted = true
    } catch {
      failure = error.localizedDescription
    }
  }
}
