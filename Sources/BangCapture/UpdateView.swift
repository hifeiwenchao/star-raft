import AppKit
import CaptureCore
import SwiftUI

struct UpdateView: View {
  @ObservedObject var controller: UpdateController
  @State private var editing = false
  @State private var draft = ""
  private var source: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 12) {
        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
        VStack(alignment: .leading, spacing: 4) {
          Text(title).font(.title2.bold())
          Text("当前版本  \(UpdateController.installedVersion)  ·  \(URL(string: controller.source)?.host ?? "")")
            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(controller.source)
        }
      }
      content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      Divider()
      HStack {
        Toggle("每天自动检查更新", isOn: $controller.automatic).toggleStyle(.checkbox)
        Spacer()
        Button("设置更新源…") {
          draft = controller.source
          editing = true
        }.buttonStyle(.link).disabled(downloading)
      }
      HStack {
        if case .available(let release) = controller.state {
          Button("跳过此版本") { controller.close(skipping: release.version) }
        }
        Spacer()
        actions
      }
    }.padding(20).frame(width: 480, height: 340)
      .sheet(isPresented: $editing) {
        VStack(alignment: .leading, spacing: 12) {
          Text("更新源").font(.headline)
          Text("填写可信的 HTTPS 更新清单地址。安装包将从同一目录下载。")
          TextField("https://…/latest.json", text: $draft)
          HStack {
            Button("恢复默认") { draft = ReleaseUpdate.defaultSource }
            Spacer()
            Button("取消") { editing = false }.keyboardShortcut(.cancelAction)
            Button("保存并检查") {
              editing = false
              controller.changeSource(source)
            }.disabled(!ReleaseUpdate.validSource(source)).keyboardShortcut(.defaultAction)
          }
        }.padding(20).frame(width: 425)
      }
  }

  private var downloading: Bool {
    if case .downloading = controller.state { return true }
    return false
  }

  private var title: String {
    switch controller.state {
    case .checking: return "正在检查更新…"
    case .current: return "星舟已是最新版本"
    case .available(let release): return "星舟 \(release.version) 可供下载"
    case .downloading(_, let progress): return progress >= 1 ? "正在校验安装包…" : "正在下载更新…"
    case .ready: return "安装包已通过校验"
    case .failed: return "无法完成更新"
    }
  }

  @ViewBuilder private var content: some View {
    switch controller.state {
    case .checking: ProgressView().progressViewStyle(.linear)
    case .current: Text("当前安装的版本无需更新。")
    case .available(let release):
      VStack(alignment: .leading, spacing: 10) {
        Text("\(release.releaseDate)  ·  \(ByteCountFormatter.string(fromByteCount: release.size, countStyle: .file))  ·  \(release.file)")
          .font(.caption).foregroundStyle(.secondary)
        ScrollView {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(release.releaseNotes.indices, id: \.self) { i in
              Text(verbatim: "•  " + release.releaseNotes[i]).textSelection(.enabled)
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    case .downloading(let release, let progress):
      VStack(alignment: .leading) {
        ProgressView(value: progress)
        Text("\(release.file)  ·  \(progress.formatted(.percent))").foregroundStyle(.secondary)
      }
    case .ready(let file):
      VStack(alignment: .leading, spacing: 8) {
        Text(file.lastPathComponent).textSelection(.enabled)
        Text("保存需要保留的会话并退出星舟，然后将磁盘映像中的星舟拖入「应用程序」替换旧版。")
      }
    case .failed(let message): Text(verbatim: message).textSelection(.enabled)
    }
  }

  @ViewBuilder private var actions: some View {
    switch controller.state {
    case .available(let release):
      Button("稍后提醒") { controller.close() }.keyboardShortcut(.cancelAction)
      Button("下载并打开") { controller.download(release) }.keyboardShortcut(.defaultAction)
    case .downloading: Button("取消下载") { controller.cancel() }.keyboardShortcut(.cancelAction)
    case .failed:
      Button("关闭") { controller.close() }.keyboardShortcut(.cancelAction)
      Button("重新检查") { controller.check() }.keyboardShortcut(.defaultAction)
    case .ready(let file):
      Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
      Button("完成") { controller.close() }.keyboardShortcut(.defaultAction)
    default: Button("关闭") { controller.close() }.keyboardShortcut(.cancelAction)
    }
  }
}
