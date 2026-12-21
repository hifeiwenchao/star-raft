import AppKit
import CaptureCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class FeedbackComposer: ObservableObject {
  @Published var content = "" { didSet { edited() } }
  @Published var email = "" { didSet { edited() } }
  @Published var category: FeedbackCategory = .other { didSet { edited() } }
  @Published private(set) var images: [FeedbackScreenshot] = []
  @Published private(set) var preparing = false
  @Published private(set) var sending = false
  @Published private(set) var locked = false
  @Published private(set) var failure: FeedbackError?
  @Published private(set) var receipt: String?
  private var operation: FeedbackSubmission?
  private var task: Task<Void, Never>?

  var readOnly: Bool { preparing || sending || locked }
  var canSubmit: Bool {
    FeedbackSubmission.isAvailable && !preparing && !sending && receipt == nil && validation == nil && failure != .conflict
  }
  private func draft() throws -> FeedbackDraft {
    try FeedbackDraft(content: content, category: category, email: email, images: images)
  }
  var validation: FeedbackError? {
    do { _ = try draft(); return nil }
    catch { return error as? FeedbackError ?? .invalid }
  }

  private func edited() {
    guard !readOnly else { return }
    failure = nil
    operation = nil
  }

  func add(_ urls: [URL]) async {
    guard !readOnly, !urls.isEmpty else { return }
    guard images.count + urls.count <= 3 else { failure = .count; return }
    preparing = true
    defer { preparing = false }
    do {
      let batch = try await Task.detached(priority: .userInitiated) {
        try urls.map { url in try autoreleasepool { try FeedbackScreenshot(file: url) } }
      }.value
      guard !Task.isCancelled else { return }
      images += batch
      failure = nil
      operation = nil
    } catch { failure = error as? FeedbackError ?? .image }
  }

  func remove(_ id: UUID) {
    guard !readOnly else { return }
    images.removeAll { $0.id == id }
    edited()
  }

  func reset() {
    guard !preparing && !sending else { return }
    locked = false
    receipt = nil
    images = []
    content = ""
    email = ""
    category = .other
  }

  func send(confirmed: Bool) {
    guard canSubmit, let draft = try? draft() else { return }
    let current = operation ?? FeedbackSubmission(draft)
    operation = current
    sending = true
    failure = nil
    task = Task {
      defer { sending = false; task = nil }
      do {
        receipt = try await current.submit(confirmed: confirmed)
        locked = true
      } catch {
        locked = await current.needsOriginalRequest
        if error is CancellationError {
          failure = locked ? .uncertain : nil
        } else {
          failure = error as? FeedbackError ?? .uncertain
        }
      }
    }
  }

  func cancel() { task?.cancel() }
}

struct FeedbackPanel: View {
  @StateObject var form: FeedbackComposer
  @Environment(\.dismiss) private var dismiss
  @State private var preview: FeedbackScreenshot?
  @State private var confirm = false
  @State private var copied = false

  private var count: Int { FeedbackDraft.normalize(form.content).unicodeScalars.count }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Label("意见反馈", systemImage: "bubble.left.and.text.bubble.right").font(.title2.bold())
        Spacer()
        if !FeedbackSubmission.isAvailable {
          Label("仅本机预览", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
        }
      }
      if let receipt = form.receipt {
        Label("已收到反馈", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        Text("回执编号").font(.headline)
        Text(receipt).font(.body.monospaced()).textSelection(.enabled)
      } else {
        editor.disabled(form.readOnly)
        if let failure = form.failure ?? form.validation, failure != .empty {
          Text(failure.localizedDescription).font(.callout).foregroundStyle(.red)
        }
        if !FeedbackSubmission.isAvailable {
          Text("在线提交尚未开放。可复制正文，关闭窗口后会清除草稿，之后也不会自动发送。")
            .font(.callout).foregroundStyle(.secondary)
        } else if form.locked && form.failure != .conflict {
          Text("提交结果待确认。原样重试可找回同一回执，无需重新上传截图。").font(.callout)
        }
      }
      Divider()
      actions
    }
    .padding(22).frame(width: 556).fixedSize(horizontal: false, vertical: true)
    .interactiveDismissDisabled(form.sending || form.preparing)
    .onDisappear { form.cancel() }
    .onChange(of: form.content) { copied = false }
    .sheet(item: $preview) { picture in
      VStack {
        if let image = NSImage(data: picture.data) {
          Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 700, maxHeight: 480)
        }
        Button("完成") { preview = nil }.keyboardShortcut(.defaultAction)
      }.padding()
    }
    .alert("确认公开展示截图？", isPresented: $confirm) {
      Button("取消", role: .cancel) { }
      Button("确认并提交") { form.send(confirmed: true) }
    } message: { Text(FeedbackDraft.privacy) }
  }

  private var editor: some View {
    VStack(alignment: .leading, spacing: 12) {
      Picker("反馈类型", selection: $form.category) {
        ForEach(FeedbackCategory.allCases, id: \.self) { category in Text(category.label).tag(category) }
      }.pickerStyle(.segmented)
      HStack {
        Text("反馈内容").font(.headline)
        Spacer()
        Text("\(count) / 2000").monospacedDigit().foregroundStyle(count > 2000 ? Color.red : .secondary)
      }
      ZStack(alignment: .topLeading) {
        TextEditor(text: $form.content).font(.body).scrollContentBackground(.hidden)
          .accessibilityLabel("反馈内容").padding(.vertical, 6)
        if form.content.isEmpty {
          Text("描述遇到的问题或希望改进的地方，也可以只添加截图。")
            .foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 7).allowsHitTesting(false)
        }
      }.padding(4).frame(height: 125)
        .background(.background, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(.quaternary))
      TextField("联系邮箱（选填，仅用于联系）", text: $form.email).textFieldStyle(.roundedBorder)
      HStack {
        Text("截图 \(form.images.count)/3").font(.headline)
        Text("PNG、JPEG 或 WebP，每张最多 5 MiB").font(.caption).foregroundStyle(.secondary)
        Spacer()
        if form.preparing { ProgressView().controlSize(.small) }
        Button("添加截图…", action: select).disabled(form.images.count == 3)
      }
      if !form.images.isEmpty {
        HStack(spacing: 12) {
          ForEach(form.images) { picture in
            ZStack(alignment: .topTrailing) {
              Button { preview = picture } label: {
                if let image = NSImage(data: picture.data) {
                  Image(nsImage: image).resizable().scaledToFit().frame(width: 150, height: 76)
                }
              }.buttonStyle(.plain).accessibilityLabel("预览截图")
              Button { form.remove(picture.id) } label: {
                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.7))
                  .font(.title3)
              }.buttonStyle(.plain).accessibilityLabel("移除截图").padding(4)
            }.background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
          }
        }
        Text(FeedbackSubmission.isAvailable ? FeedbackDraft.privacy :
          "截图仅在本机预览。将来若提交截图，拿到公开链接的人无需登录即可查看。请先打码，下架后也无法收回他人已保存的副本。")
          .font(.callout).foregroundStyle(.secondary)
      }
      if !FeedbackSubmission.isAvailable || form.images.isEmpty {
        Text("正式提交后，服务端会保留反馈和截图 90 天。").font(.caption).foregroundStyle(.secondary)
      }
      Text("反馈独立于使用统计和崩溃报告，不附带安装 ID、日志或抓包记录。")
        .font(.caption).foregroundStyle(.secondary)
    }
  }

  private var actions: some View {
    HStack {
      Button(form.receipt != nil ? "复制回执" : copied ? "已复制" : "复制正文") {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(form.receipt ?? form.content, forType: .string)
      }.disabled(form.receipt == nil && form.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      Spacer()
      if form.sending {
        ProgressView().controlSize(.small)
        Button("停止发送") { form.cancel() }
      } else {
        if form.locked { Button("新建反馈") { form.reset() } }
        Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
        if form.receipt == nil {
          Button(form.locked ? "原样重试" : "提交反馈") {
            if form.images.isEmpty { form.send(confirmed: false) }
            else { confirm = true }
          }.keyboardShortcut(.defaultAction).disabled(!form.canSubmit)
        }
      }
    }
  }

  private func select() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.png, .jpeg, .webP]
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK else { return }
    let urls = panel.urls
    Task { await form.add(urls) }
  }
}
