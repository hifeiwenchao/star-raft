import AppKit
import CaptureCore
import SwiftUI

struct InspectorRow: Identifiable, Sendable, Equatable {
  let id: String
  let name: String
  let value: String
}

enum InspectorPreview {
  static func text(_ value: String) -> String {
    TextPreview.make(value, maxBytes: 512, lineBytes: 512, maxLines: 1).text
  }
}

/// Route the first drag to the text field before NSTableView starts row selection.
private final class InspectorTableView: NSTableView {
  override func menu(for event: NSEvent) -> NSMenu? {
    field(at: event)?.menu ?? super.menu(for: event)
  }

  private func field(at event: NSEvent) -> NSTextField? {
    let point = convert(event.locationInWindow, from: nil)
    let row = row(at: point), column = column(at: point)
    guard row >= 0, column >= 0 else { return nil }
    return view(atColumn: column, row: row, makeIfNecessary: false) as? NSTextField
  }

  override func mouseDown(with event: NSEvent) {
    if let field = field(at: event) {
      field.mouseDown(with: event)
    } else {
      super.mouseDown(with: event)
    }
  }
}

struct InspectorKeyValueTable: NSViewRepresentable {
  @EnvironmentObject var store: AppStore
  let rows: [InspectorRow]

  func makeCoordinator() -> Coordinator { Coordinator(store: store) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = true
    let table = InspectorTableView()
    table.style = .inset
    table.usesAlternatingRowBackgroundColors = true
    table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    for title in ["Name", "Value"] {
      let column = NSTableColumn(identifier: .init(title))
      column.title = title
      column.minWidth = title == "Name" ? 110 : 160
      column.width = title == "Name" ? 175 : 600
      if title == "Name" { column.maxWidth = 260 }
      table.addTableColumn(column)
    }
    table.delegate = context.coordinator
    table.dataSource = context.coordinator
    scroll.documentView = table
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard context.coordinator.rows != rows else { return }
    context.coordinator.rows = rows
    (scroll.documentView as? NSTableView)?.reloadData()
  }

  @MainActor final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
    let store: AppStore
    var rows: [InspectorRow] = []
    init(store: AppStore) { self.store = store }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
      guard let id = column?.identifier else { return nil }
      let name = id.rawValue == "Name"
      let text = name ? rows[row].name : rows[row].value
      let field = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField ?? NSTextField(labelWithString: "")
      field.identifier = id
      field.isSelectable = true
      field.font = .systemFont(ofSize: 12)
      field.usesSingleLineMode = true
      field.lineBreakMode = .byTruncatingTail
      field.stringValue = InspectorPreview.text(text)
      let menu = NSMenu()
      let item = menu.addItem(withTitle: name ? "复制名称" : "复制完整值", action: #selector(copyFull(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = text
      field.menu = menu
      return field
    }

    @objc private func copyFull(_ item: NSMenuItem) {
      if let text = item.representedObject as? String { store.copy(text) }
    }
  }
}

/// A fixed scroll viewport avoids SwiftUI asking a giant network body for its ideal size.
struct InspectorTextPane: View {
  let text: String
  var syntaxJSON = false
  var sourceID = ""
  var allowsFullContent = false
  @EnvironmentObject var store: AppStore
  @State private var query = ""
  @State private var matches: [NSRange] = []
  @State private var matchIndex = 0
  @State private var limited = false
  @State private var searching = false
  @State private var showingFullContent = false
  @State private var completedSearch: SearchRequest?
  @FocusState private var searchFocused: Bool
  private struct SearchRequest: Hashable {
    let text: String
    let query: String
    let sourceID: String
  }
  private var request: SearchRequest { SearchRequest(text: text, query: query, sourceID: sourceID) }
  private var currentMatch: NSRange? {
    completedSearch == request && matches.indices.contains(matchIndex) ? matches[matchIndex] : nil
  }
  var body: some View {
    let preview = TextPreview.make(text)
    let window = showingFullContent ? nil : currentMatch.map { TextSearch.window(in: text, match: $0) }
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Button { searchFocused = true } label: { Image(systemName: "magnifyingglass") }
          .keyboardShortcut("f", modifiers: .command).buttonStyle(.plain)
          .help("搜索全部已捕获正文（⌘F）")
        TextField("搜索全部已捕获正文", text: $query)
          .textFieldStyle(.plain).focused($searchFocused)
          .onSubmit { moveMatch(1) }
        if !query.isEmpty {
          Text(searching || completedSearch != request ? "搜索中…" : "\(matches.isEmpty ? 0 : matchIndex + 1)/\(matches.count)\(limited ? "+" : "")")
            .foregroundStyle(.secondary)
          Button { moveMatch(-1) } label: { Image(systemName: "chevron.up") }.disabled(matches.isEmpty)
          Button { moveMatch(1) } label: { Image(systemName: "chevron.down") }.disabled(matches.isEmpty)
          Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
        }
      }.font(.system(size: 11)).padding(.horizontal, 8).frame(height: 27).background(.bar)
      InspectorNativeText(text: window?.text ?? (showingFullContent ? text : preview.text), syntaxJSON: syntaxJSON,
        highlight: showingFullContent ? currentMatch : window?.highlight)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      if window != nil || preview.truncated {
        HStack {
          Text(window != nil ? "显示命中附近内容；搜索覆盖全部已捕获正文。" : showingFullContent ? "已展示全部已捕获内容。" : "仅预览部分内容；复制/保存保留完整捕获数据。")
            .font(.caption).foregroundStyle(.secondary)
          Spacer()
          if allowsFullContent, preview.truncated {
            Button(showingFullContent && window == nil ? "收起预览" : "展示全部内容") {
              if window != nil { showingFullContent = true; query = "" }
              else { showingFullContent.toggle() }
            }.font(.caption)
          }
          Button("复制完整内容") { store.copy(text) }.font(.caption)
        }.padding(.horizontal, 8).padding(.vertical, 4).background(.bar)
      }
    }
    .task(id: request) {
      let captured = request
      searching = !captured.query.isEmpty
      let worker = Task.detached(priority: .utility) { TextSearch.find(captured.query, in: captured.text) }
      let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
      guard !Task.isCancelled else { return }
      matches = result.ranges
      limited = result.limited
      matchIndex = min(matchIndex, max(0, matches.count - 1))
      completedSearch = captured
      searching = false
    }
    .onChange(of: sourceID) { _, _ in matchIndex = 0; showingFullContent = false }
    .onChange(of: query) { _, _ in matchIndex = 0 }
  }

  private func moveMatch(_ offset: Int) {
    guard completedSearch == request, !matches.isEmpty else { return }
    matchIndex = (matchIndex + offset + matches.count) % matches.count
  }
}

private struct InspectorNativeText: NSViewRepresentable {
  let text: String
  let syntaxJSON: Bool
  var highlight: NSRange? = nil
  final class Coordinator {
    var text: String?
    var syntaxJSON = false
    var highlight: NSRange?
  }
  func makeCoordinator() -> Coordinator { Coordinator() }
  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    let view = NSTextView()
    view.isEditable = false
    view.isSelectable = true
    view.isRichText = false
    view.drawsBackground = true
    view.backgroundColor = .textBackgroundColor
    view.textContainerInset = NSSize(width: 8, height: 8)
    view.isHorizontallyResizable = true
    view.isVerticallyResizable = true
    view.autoresizingMask = []
    view.textContainer?.widthTracksTextView = false
    view.textContainer?.containerSize = NSSize(width: 1_000_000, height: CGFloat.greatestFiniteMagnitude)
    view.layoutManager?.allowsNonContiguousLayout = true
    view.minSize = .zero
    view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    scroll.documentView = view
    return scroll
  }
  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard context.coordinator.text != text || context.coordinator.syntaxJSON != syntaxJSON || context.coordinator.highlight != highlight,
      let view = scroll.documentView as? NSTextView else { return }
    context.coordinator.text = text
    context.coordinator.syntaxJSON = syntaxJSON
    context.coordinator.highlight = highlight
    let attributed = NSMutableAttributedString(string: text, attributes: [
      .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
      .foregroundColor: NSColor.textColor,
    ])
    // Large explicit expansions keep all text while avoiding expensive token styling.
    if syntaxJSON, text.utf8.count <= 262_144 {
      let pattern = #""(?:\\.|[^"\\])*"|\b(?:true|false|null)\b|-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#
      if let regex = try? NSRegularExpression(pattern: pattern) {
        let ns = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
          var next = NSMaxRange(match.range)
          while next < ns.length, [9, 10, 13, 32].contains(ns.character(at: next)) { next += 1 }
          let isKey = next < ns.length && ns.character(at: next) == 58
          let color: NSColor = ns.character(at: match.range.location) == 34 ? (isKey ? .systemRed : .systemOrange) : .systemBlue
          attributed.addAttribute(.foregroundColor, value: color, range: match.range)
        }
      }
    }
    if let highlight, NSMaxRange(highlight) <= attributed.length {
      attributed.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.5), range: highlight)
    }
    view.textStorage?.setAttributedString(attributed)
    if let highlight {
      view.setSelectedRange(highlight)
      view.scrollRangeToVisible(highlight)
    } else { view.scrollToBeginningOfDocument(nil) }
  }
}
