import CaptureCore
import SwiftUI

extension CaptureAnnotation.ColorMark {
  var title: String {
    switch self {
    case .red: return "红色"
    case .orange: return "橙色"
    case .yellow: return "黄色"
    case .green: return "绿色"
    case .blue: return "蓝色"
    case .purple: return "紫色"
    }
  }
  var tint: Color {
    switch self {
    case .red: return .red
    case .orange: return .orange
    case .yellow: return .yellow
    case .green: return .green
    case .blue: return .blue
    case .purple: return .purple
    }
  }
}

struct CaptureAnnotationFilterPicker: View {
  @EnvironmentObject private var store: AppStore

  var body: some View {
    Picker("请求标记", selection: $store.annotationFilter) {
      Text("全部请求").tag(CaptureAnnotationFilter.all)
      Text("已收藏").tag(CaptureAnnotationFilter.favorites)
      Text("有备注").tag(CaptureAnnotationFilter.notes)
      ForEach(CaptureAnnotation.ColorMark.allCases, id: \.self) { color in
        Text(color.title).tag(CaptureAnnotationFilter.marked(color))
      }
    }
  }
}

struct CaptureAnnotationEditor: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  let flowID: String
  @State private var draft: CaptureAnnotation

  init(flow: CaptureFlow) {
    flowID = flow.id
    _draft = State(initialValue: flow.annotation ?? CaptureAnnotation())
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Toggle("固定到列表顶部", isOn: Binding(get: { draft.isPinned == true }, set: { draft.isPinned = $0 ? true : nil }))
      Toggle("收藏请求", isOn: $draft.isFavorite)
      Picker("标记颜色", selection: $draft.color) {
        Text("无").tag(nil as CaptureAnnotation.ColorMark?)
        ForEach(CaptureAnnotation.ColorMark.allCases, id: \.self) { color in
          Label(color.title, systemImage: "circle.fill").foregroundStyle(color.tint).tag(Optional(color))
        }
      }
      TextField("请求备注", text: $draft.note, axis: .vertical)
        .textFieldStyle(.roundedBorder).lineLimit(2...5)
      if draft.note.utf8.count > CaptureAnnotation.maximumNoteBytes {
        Text("备注最多 4 KiB").font(.caption).foregroundStyle(.red)
      }
      HStack {
        Button("取消") { dismiss() }
        Spacer()
        Button("保存") {
          store.setAnnotation(draft, for: flowID)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(draft.note.utf8.count > CaptureAnnotation.maximumNoteBytes)
      }
    }
    .frame(width: 260).padding(14)
  }
}

struct SessionRecoveryMenu: View {
  @ObservedObject var store: AppStore
  var body: some View {
    Menu("自动恢复") {
      Toggle("自动保存恢复快照", isOn: Binding(get: { store.recoveryEnabled }, set: store.setRecoveryEnabled))
      if store.recoveryEnabled {
        Text(store.protectedSession ? "加密会话已暂停自动恢复及归档" : store.recoveryStatus)
        Picker("恢复快照有效期", selection: $store.retentionDays) {
          ForEach([1, 3, 7, 14, 30], id: \.self) { days in Text("\(days) 天").tag(days) }
        }
        Toggle("每 5 分钟归档有变化的明文快照（最多 5 份）", isOn: $store.archiveEnabled)
        Button("打开恢复与归档目录") {
          NSWorkspace.shared.open(store.certificateDirectory.appendingPathComponent("Recovery"))
        }
        Text("快照含原始请求和凭证，仅存本机")
      }
      Divider()
      Button("清理本机历史和归档…") {
        let alert = NSAlert()
        alert.messageText = "清理恢复快照、自动归档、最近会话路径、重发历史和已保存搜索？"
        alert.informativeText = "不会删除手动保存的文件、代理设置或当前抓包记录。"
        alert.addButton(withTitle: "清理")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn { store.clearHistory() }
      }
      Button("清理本机恢复快照") { store.clearRecoverySnapshot() }
    }
  }
}
