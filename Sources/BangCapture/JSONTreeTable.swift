import AppKit
import CaptureCore
import SwiftUI

private final class SelectableOutline: NSOutlineView {
  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let r = row(at: point), c = column(at: point)
    if r >= 0, c >= 0, event.clickCount == 1,
       let cell = view(atColumn: c, row: r, makeIfNecessary: false) as? NSTableCellView,
       let field = cell.textField, field.bounds.contains(field.convert(point, from: self)) {
      selectRowIndexes([r], byExtendingSelection: false)
      field.mouseDown(with: event)
    } else { super.mouseDown(with: event) }
  }
}

struct JSONTreeTable: NSViewRepresentable {
  let nodes: [JSONValueNode]
  var sourceText = ""

  func makeCoordinator() -> Coordinator { Coordinator(sourceText: sourceText) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = true
    scroll.autohidesScrollers = true
    let outline = SelectableOutline()
    outline.headerView = NSTableHeaderView()
    outline.usesAlternatingRowBackgroundColors = true
    outline.rowHeight = 20
    outline.intercellSpacing = NSSize(width: 8, height: 1)
    outline.indentationPerLevel = 14
    outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    outline.allowsMultipleSelection = false
    outline.allowsEmptySelection = true
    for (name, title, width) in [("name", "Name", 210.0), ("type", "Type", 75.0), ("value", "Value", 380.0)] {
      let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(name))
      column.title = title
      column.width = width
      column.minWidth = name == "type" ? 55 : 90
      column.resizingMask = .userResizingMask
      outline.addTableColumn(column)
    }
    outline.outlineTableColumn = outline.tableColumns[0]
    outline.dataSource = context.coordinator
    outline.delegate = context.coordinator
    outline.target = context.coordinator
    outline.doubleAction = #selector(Coordinator.doubleClicked(_:))
    let menu = NSMenu()
    menu.delegate = context.coordinator
    outline.menu = menu
    context.coordinator.outline = outline
    scroll.documentView = outline
    context.coordinator.replace(nodes, in: outline)
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.sourceText = sourceText
    guard let outline = scroll.documentView as? NSOutlineView else { return }
    context.coordinator.replace(nodes, in: outline)
  }

  static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
    guard let outline = scroll.documentView as? NSOutlineView else { return }
    outline.delegate = nil
    outline.dataSource = nil
    outline.target = nil
    outline.menu?.delegate = nil
    outline.menu = nil
    coordinator.copyTask?.cancel()
    coordinator.outline = nil
  }

  @MainActor final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    var sourceText: String
    weak var outline: NSOutlineView?
    var copyTask: Task<Void, Never>?
    init(sourceText: String) { self.sourceText = sourceText }
    private var previous: [JSONValueNode]?
    private var roots: [Item] = []
    private var itemsByID: [String: Item] = [:]

    final class Item: NSObject {
      let node: JSONValueNode
      let children: [Item]
      init(_ node: JSONValueNode) {
        self.node = node
        children = (node.children ?? []).map(Item.init)
      }
      var isContainer: Bool { node.children != nil }
    }

    func replace(_ nodes: [JSONValueNode], in outline: NSOutlineView) {
      guard previous != nodes else { return }
      var expandedIDs = Set<String>()
      for (id, item) in itemsByID where outline.isItemExpanded(item) { expandedIDs.insert(id) }
      let selectedID = (outline.item(atRow: outline.selectedRow) as? Item)?.node.id
      previous = nodes
      roots = nodes.map(Item.init)
      itemsByID = [:]
      func index(_ item: Item) {
        itemsByID[item.node.id] = item
        for child in item.children { index(child) }
      }
      for item in roots { index(item) }
      outline.reloadData()
      // Expand ancestors before descendants, independent of dictionary iteration order.
      func restore(_ item: Item) {
        if expandedIDs.contains(item.node.id) { outline.expandItem(item) }
        for child in item.children { restore(child) }
      }
      for item in roots { restore(item) }
      if let selectedID, let item = itemsByID[selectedID] {
        let row = outline.row(forItem: item)
        if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
      }
    }

    @objc func doubleClicked(_ sender: NSOutlineView) {
      guard sender.clickedRow >= 0,
        let item = sender.item(atRow: sender.clickedRow) as? Item,
        item.isContainer else { return }
      if sender.isItemExpanded(item) { sender.collapseItem(item) }
      else { sender.expandItem(item) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
      menu.removeAllItems()
      guard let outline, outline.clickedRow >= 0,
        let item = outline.item(atRow: outline.clickedRow) as? Item else { return }
      let pointer = item.node.id.hasPrefix("json:") ? String(item.node.id.dropFirst(5)) : item.node.id
      for (title, action) in [
        ("复制名称", #selector(copyName(_:))),
        ("复制完整值", #selector(copyValue(_:))),
        ("展开全部", #selector(expandAll(_:))),
        ("折叠全部", #selector(collapseAll(_:))),
        ("复制 JSONPath", #selector(copyPath(_:))),
        ("查看时间、Base64 或内嵌 JSON…", #selector(inspectValue(_:))),
        ("复制 JSON Pointer", #selector(copyPointer(_:))),
      ] {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.representedObject = ["pointer": pointer, "source": sourceText]
        menu.addItem(entry)
      }
    }

    private func paste(_ value: String) {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(value, forType: .string)
    }

    @objc private func expandAll(_ sender: NSMenuItem) { outline?.expandItem(nil, expandChildren: true) }
    @objc private func collapseAll(_ sender: NSMenuItem) { outline?.collapseItem(nil, collapseChildren: true) }
    @objc private func copyPath(_ sender: NSMenuItem) {
      guard let payload = sender.representedObject as? [String: String], let pointer = payload["pointer"], let text = payload["source"],
        let result = JSONInspection.path(pointer: pointer, from: text) else { return }
      paste(result)
    }
    @objc private func inspectValue(_ sender: NSMenuItem) {
      guard let payload = sender.representedObject as? [String: String], let pointer = payload["pointer"], let text = payload["source"],
        let value = JSONInspection.copyValue(pointer: pointer, from: text) else { return }
      let alert = NSAlert()
      alert.messageText = "值预览"
      var preview = value
      if [10, 13].contains(value.count), let n = Int64(value) {
        preview = Date(timeIntervalSince1970: Double(n) / (value.count == 13 ? 1000 : 1)).formatted(date: .complete, time: .complete)
      } else if let data = Data(base64Encoded: value), let decoded = String(data: data, encoding: .utf8) { preview = decoded }
      let body = JSONInspection.parse(preview)?.formatted ?? preview
      let scroll = NSTextView.scrollableTextView()
      scroll.frame = NSRect(x: 0, y: 0, width: 440, height: 245)
      let view = scroll.documentView as? NSTextView
      view?.isEditable = false
      view?.string = TextPreview.make(body, maxBytes: 65536, lineBytes: 2048, maxLines: 500).text
      alert.accessoryView = scroll
      alert.runModal()
    }

    @objc private func copyPointer(_ sender: NSMenuItem) {
      if let payload = sender.representedObject as? [String: String], let pointer = payload["pointer"] { paste(pointer) }
    }

    @objc private func copyName(_ sender: NSMenuItem) {
      guard let payload = sender.representedObject as? [String: String], let pointer = payload["pointer"] else { return }
      let name = pointer.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
      paste(name.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~"))
    }

    @objc private func copyValue(_ sender: NSMenuItem) {
      guard let payload = sender.representedObject as? [String: String],
        let pointer = payload["pointer"], let text = payload["source"] else { return }
      copyTask?.cancel()
      copyTask = Task { [weak self] in
        let worker = Task.detached(priority: .utility) { JSONInspection.copyValue(pointer: pointer, from: text) }
        let value = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, let value else { return }
        self?.paste(value)
      }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
      (item as? Item)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
      if let item = item as? Item { return item.children[index] }
      return roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
      (item as? Item)?.isContainer ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
      guard let item = item as? Item, let column = tableColumn else { return nil }
      let nameColumn = column.identifier.rawValue == "name"
      let identifier = NSUserInterfaceItemIdentifier(nameColumn ? "json-name-cell" : "json-value-cell")
      let cell: NSTableCellView
      if let reused = outlineView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
        cell = reused
      } else {
        cell = NSTableCellView()
        cell.identifier = identifier
        let text = NSTextField(labelWithString: "")
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        text.lineBreakMode = .byTruncatingTail
        text.maximumNumberOfLines = 1
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        if nameColumn {
          let icon = NSImageView()
          icon.translatesAutoresizingMaskIntoConstraints = false
          cell.addSubview(icon)
          cell.imageView = icon
          NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
          ])
        } else {
          text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2).isActive = true
        }
        NSLayoutConstraint.activate([
          text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -3),
          text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
      }
      let value: String
      switch column.identifier.rawValue {
      case "name": value = item.node.name
      case "type": value = item.node.type
      default: value = item.node.value
      }
      cell.textField?.stringValue = InspectorPreview.text(value)
      cell.textField?.textColor = column.identifier.rawValue == "type" ? .secondaryLabelColor : .labelColor
      cell.toolTip = InspectorPreview.text(nameColumn ? item.node.name : item.node.value)
      if nameColumn {
        cell.imageView?.image = NSImage(systemSymbolName: item.isContainer ? "folder.fill" : "doc", accessibilityDescription: nil)
        cell.imageView?.contentTintColor = item.isContainer ? .systemBlue : .secondaryLabelColor
      }
      return cell
    }
  }
}
