import AppKit
import CaptureCore
import SwiftUI

struct UpdateView: View {
  @ObservedObject var controller: UpdateController

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 12) {
        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
        VStack(alignment: .leading, spacing: 4) {
          Text(title).font(.title2.bold())
          Text("当前版本  \(UpdateController.installedVersion)").foregroundStyle(.secondary)
        }
      }
      content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      Divider()
      Toggle("每天自动检查更新", isOn: $controller.automatic).toggleStyle(.checkbox)
      HStack {
        if case .available(let release) = controller.state {
          Button("跳过此版本") { controller.close(skipping: release.version) }
        }
        Spacer()
        actions
      }
    }.padding(20).frame(width: 480, height: 340)
  }

  private var title: String {
    switch controller.state {
    case .checking: return "正在检查更新…"
    case .current: return "星舟已是最新版本"
    case .available(let release): return "可更新至星舟 \(release.version)"
    case .downloading(_, let progress): return progress >= 1 ? "正在验证并准备更新…" : "正在下载更新…"
    case .installing: return "正在安装更新…"
    case .failed: return "无法完成更新"
    }
  }

  @ViewBuilder private var content: some View {
    switch controller.state {
    case .checking: ProgressView().progressViewStyle(.linear)
    case .current: Text("当前安装的版本无需更新。")
    case .available(let release):
      VStack(alignment: .leading, spacing: 10) {
        Text("\(release.releaseDate)  ·  \(ByteCountFormatter.string(fromByteCount: release.size, countStyle: .file))")
          .font(.caption).foregroundStyle(.secondary)
        ScrollView {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(release.releaseNotes.indices, id: \.self) { i in
              Text(verbatim: "•  " + release.releaseNotes[i]).textSelection(.enabled)
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }
        Text("更新完成后，星舟会自动重新打开。").foregroundStyle(.secondary)
      }
    case .downloading(let release, let progress):
      VStack(alignment: .leading) {
        if progress < 1 {
          ProgressView(value: progress)
          Text("星舟 \(release.version)  ·  \(progress.formatted(.percent))").foregroundStyle(.secondary)
        } else {
          ProgressView().progressViewStyle(.linear)
          Text("正在检查安装包、开发者签名和 Apple 公证。").foregroundStyle(.secondary)
        }
      }
    case .installing(let release, _):
      VStack(alignment: .leading, spacing: 8) {
        ProgressView().progressViewStyle(.linear)
        Text("即将重新打开星舟 \(release.version)。").foregroundStyle(.secondary)
      }
    case .failed(let message):
      ScrollView { Text(verbatim: message).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
    }
  }

  @ViewBuilder private var actions: some View {
    switch controller.state {
    case .available:
      Button("稍后提醒") { controller.close() }.keyboardShortcut(.cancelAction)
      Button("立即更新") { controller.install() }.keyboardShortcut(.defaultAction)
    case .downloading: Button("取消更新") { controller.cancel() }.keyboardShortcut(.cancelAction)
    case .failed:
      Button("关闭") { controller.close() }.keyboardShortcut(.cancelAction)
      Button("重新检查") { controller.check() }.keyboardShortcut(.defaultAction)
    case .installing: EmptyView()
    default: Button("关闭") { controller.close() }.keyboardShortcut(.cancelAction)
    }
  }
}
