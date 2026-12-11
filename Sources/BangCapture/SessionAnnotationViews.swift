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

struct CaptureAnnotationFilterMenu: View {
  @EnvironmentObject private var store: AppStore

  var body: some View {
    Menu {
      Picker("请求标记", selection: $store.annotationFilter) {
        Text("全部请求").tag(CaptureAnnotationFilter.all)
        Text("已收藏").tag(CaptureAnnotationFilter.favorites)
        Text("有备注").tag(CaptureAnnotationFilter.notes)
        ForEach(CaptureAnnotation.ColorMark.allCases, id: \.self) { color in
          Text(color.title).tag(CaptureAnnotationFilter.marked(color))
        }
      }.pickerStyle(.inline)
    } label: {
      Image(systemName: store.annotationFilter == .all ? "tag" : "tag.fill")
        .foregroundStyle(store.annotationFilter == .all ? Color.secondary : .accentColor)
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    .help("按收藏、颜色或备注筛选").accessibilityLabel("按标记筛选")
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
        Text(store.recoveryStatus)
        Text("保留最新一份，最多 128 MiB，7 天后过期")
        Text("快照含原始请求和凭证，仅存本机")
      }
      Divider()
      Button("清理本机恢复快照") { store.clearRecoverySnapshot() }
    }
  }
}
