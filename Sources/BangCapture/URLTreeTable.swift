import AppKit
import CaptureCore
import SwiftUI

enum RequestCopyOption: Int {
  case url, curl, mappedURL, mappedCurl

  func text(for flow: CaptureFlow) throws -> String {
    switch self {
    case .url: return flow.url
    case .mappedURL: return flow.effectiveURL
    case .curl, .mappedCurl:
      guard !flow.incompleteRequestBody else {
        throw RequestDraft.DraftError("请求正文不完整或已省略，无法复制 cURL。请使用完整记录。")
      }
      return FlowActions.curlCommand(for: flow, useMappedURL: self == .mappedCurl)
    }
  }
}

struct URLTreeTable: NSViewRepresentable {
  let tree: RequestTreeSnapshot
  let sessionTree: RequestTreeSnapshot
  @Binding var selectedID: String?
  @Binding var followLatest: Bool
  var requestStates: [String: RequestVisualState] = [:]
  var annotations: [String: CaptureAnnotation] = [:]

  var latestFlowID: String? = nil
  var onMap: ((String) -> Void)? = nil
  var onExclude: ((String) -> Void)? = nil
  var onMapDirectory: ((String) -> Void)? = nil
  var onRecording: ((String, Bool) -> Void)? = nil
  var onMapLocal: ((String) -> Void)? = nil
  var onDecrypt: ((String) -> Void)?
  var onMock: ((String) -> Void)? = nil
  var onThrottle: (() -> Void)? = nil
  var canReplay: (String) -> Bool
  var onEditReplay: ((String) -> Void)?
  var onRepeat: ((String) -> Void)?
  var hasMappedURL: (String) -> Bool
  var onCopy: ((String, RequestCopyOption) -> Void)?
  var onAnnotate: ((String) -> Void)?

  init(tree: RequestTreeSnapshot, sessionTree: RequestTreeSnapshot, selectedID: Binding<String?>, followLatest: Binding<Bool> = .constant(false),
    requestStates: [String: RequestVisualState] = [:], annotations: [String: CaptureAnnotation] = [:],
    latestFlowID: String? = nil,
    onMap: ((String) -> Void)? = nil, onExclude: ((String) -> Void)? = nil,
    onMapDirectory: ((String) -> Void)? = nil, onRecording: ((String, Bool) -> Void)? = nil,
    onMapLocal: ((String) -> Void)? = nil, onThrottle: (() -> Void)? = nil, onMock: ((String) -> Void)? = nil, onDecrypt: ((String) -> Void)? = nil,
    canReplay: @escaping (String) -> Bool = { _ in false }, onEditReplay: ((String) -> Void)? = nil,
    onRepeat: ((String) -> Void)? = nil, hasMappedURL: @escaping (String) -> Bool = { _ in false },
    onCopy: ((String, RequestCopyOption) -> Void)? = nil, onAnnotate: ((String) -> Void)? = nil) {
    self.canReplay = canReplay
    self.onEditReplay = onEditReplay
    self.onRepeat = onRepeat
    self.hasMappedURL = hasMappedURL
    self.onCopy = onCopy
    self.onAnnotate = onAnnotate
    self.onDecrypt = onDecrypt
    self.onMock = onMock
    self.tree = tree
    self.sessionTree = sessionTree
    _selectedID = selectedID
    _followLatest = followLatest
    self.requestStates = requestStates
    self.annotations = annotations
    self.latestFlowID = latestFlowID
    self.onMap = onMap
    self.onExclude = onExclude
    self.onMapDirectory = onMapDirectory
    self.onRecording = onRecording
    self.onMapLocal = onMapLocal
    self.onThrottle = onThrottle
  }

  func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    scroll.backgroundColor = .textBackgroundColor
    let outline = NSOutlineView()
    outline.headerView = nil
    outline.style = .fullWidth
    outline.rowSizeStyle = .custom
    outline.rowHeight = 18
    outline.intercellSpacing = NSSize(width: 0, height: 1)
    outline.indentationPerLevel = 14
    outline.selectionHighlightStyle = .regular
    outline.backgroundColor = .textBackgroundColor
    outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    outline.allowsMultipleSelection = false
    outline.allowsEmptySelection = true
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("url"))
    column.minWidth = 100
    column.width = 340
    column.resizingMask = .autoresizingMask
    outline.addTableColumn(column)
    outline.outlineTableColumn = column
    outline.dataSource = context.coordinator
    outline.delegate = context.coordinator
    outline.target = context.coordinator
    outline.doubleAction = #selector(Coordinator.doubleClicked(_:))
    let menu = NSMenu()
    menu.autoenablesItems = false
    menu.delegate = context.coordinator
    outline.menu = menu
    context.coordinator.outline = outline
    scroll.documentView = outline
    context.coordinator.observeScrolling(scroll)
    context.coordinator.update(selectedID: selectedID, outline: outline, scroll: scroll)
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.parent = self
    guard let outline = scroll.documentView as? NSOutlineView else { return }
    context.coordinator.update(selectedID: selectedID, outline: outline, scroll: scroll)
  }

  static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
    coordinator.stopHighlighting()
    NotificationCenter.default.removeObserver(coordinator)
    guard let outline = scroll.documentView as? NSOutlineView else { return }
    outline.delegate = nil
    outline.dataSource = nil
    outline.target = nil
    outline.doubleAction = nil
    outline.menu?.delegate = nil
    outline.menu = nil
    coordinator.outline = nil
  }

  @MainActor final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    var parent: URLTreeTable
    weak var outline: NSOutlineView?
    private var roots: [Item] = []
    private var byID: [String: Item] = [:]
    private var leaves: [String: Item] = [:]
    private var displayedTree: RequestTreeSnapshot?
    private var observedSession: RequestTreeSnapshot?
    private var expandedIDs = Set<String>()
    private var suppressSelection = false
    private var restoring = false
    private var highlightStarted: [String: TimeInterval] = [:]
    private var branchHighlightStarted: [String: TimeInterval] = [:]
    private var highlightTimer: Timer?
    private let highlightDuration: TimeInterval = 3
    private var previousUserScrollY: CGFloat = 0
    private var wasFollowing = false
    private var selectedDirectoryID: String?
    private var displayedRequestStates: [String: RequestVisualState] = [:]
    private var displayedAnnotations: [String: CaptureAnnotation] = [:]

    init(parent: URLTreeTable) { self.parent = parent }


    final class Item: NSObject {
      let id: String
      let title: String
      let flowID: String?
      let url: String?
      let children: [Item]?
      let directoryMappingURL: String?
      weak var parent: Item?
      init(_ node: FlowURLNode) {
        id = node.id
        title = node.title
        flowID = node.flow?.id
        url = node.flow?.effectiveURL
        children = node.children?.map(Item.init)
        directoryMappingURL = node.directoryMappingURL
        super.init()
        children?.forEach { $0.parent = self }
      }
    }

    func update(selectedID: String?, outline: NSOutlineView, scroll: NSScrollView) {
      let hierarchyChanged = displayedTree !== parent.tree
      let sessionChanged = observedSession !== parent.sessionTree
      let hasNewRequests = sessionChanged && observeRequests()
      if sessionChanged {
        expandedIDs.formIntersection(parent.sessionTree.nodeIDs)
        observedSession = parent.sessionTree
      }
      let justEnabledFollow = parent.followLatest && !wasFollowing
      wasFollowing = parent.followLatest
      suppressSelection = true
      defer { suppressSelection = false }
      if hierarchyChanged {
        let scrollPosition = scroll.contentView.bounds.origin
        let oldTop = max(0, outline.row(at: NSPoint(x: 1, y: scrollPosition.y)))
        let oldVisibleIDs = (0..<outline.numberOfRows).compactMap { row -> (String, Int)? in
          guard let item = outline.item(atRow: row) as? Item else { return nil }
          return (item.id, row)
        }
        let topOffset = outline.numberOfRows > oldTop ? scrollPosition.y - outline.rect(ofRow: oldTop).minY : 0
        displayedTree = parent.tree
        roots = parent.tree.roots.map(Item.init)
        byID = [:]
        leaves = [:]
        func index(_ item: Item) {
          byID[item.id] = item
          if let id = item.flowID { leaves[id] = item }
          for child in item.children ?? [] { index(child) }
        }
        for root in roots { index(root) }

        restoring = true
        outline.reloadData()
        func restore(_ item: Item) {
          if expandedIDs.contains(item.id) { outline.expandItem(item) }
          for child in item.children ?? [] { restore(child) }
        }
        for root in roots { restore(root) }
        restoring = false
        // Anchor the same content, not the same absolute coordinate, when new rows arrive.
        let candidates = oldVisibleIDs.sorted { abs($0.1 - oldTop) < abs($1.1 - oldTop) }
        var restoredPosition = scrollPosition
        for (id, oldRow) in candidates {
          guard let item = byID[id] else { continue }
          let row = outline.row(forItem: item)
          guard row >= 0 else { continue }
          restoredPosition.y = outline.rect(ofRow: row).minY + topOffset + CGFloat(oldTop - oldRow) * 19
          break
        }
        let maximumY = max(0, outline.frame.height - scroll.contentView.bounds.height)
        restoredPosition.y = min(maximumY, max(0, restoredPosition.y))
        scroll.contentView.scroll(to: restoredPosition)
        scroll.reflectScrolledClipView(scroll.contentView)
      }
      if hierarchyChanged || hasNewRequests {
        branchHighlightStarted.removeAll(keepingCapacity: true)
        for (id, start) in highlightStarted {
          var ancestor = leaves[id]?.parent
          while let item = ancestor {
            branchHighlightStarted[item.id] = max(start, branchHighlightStarted[item.id] ?? 0)
            ancestor = item.parent
          }
        }
      }
      if selectedID != nil { selectedDirectoryID = nil }
      if let id = selectedDirectoryID, !parent.sessionTree.nodeIDs.contains(id) { selectedDirectoryID = nil }
      let selected = selectedID.flatMap { leaves[$0] } ?? selectedDirectoryID.flatMap { byID[$0] }
      let row = selected.map { outline.row(forItem: $0) } ?? -1
      if row >= 0 {
        if outline.selectedRow != row { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
      } else if outline.selectedRow >= 0 {
        outline.deselectAll(nil)
      }
      refreshHighlights()
      if displayedRequestStates != parent.requestStates || displayedAnnotations != parent.annotations {
        displayedRequestStates = parent.requestStates
        displayedAnnotations = parent.annotations
        // Status changes do not alter hierarchy. Patch visible cells without
        // reloadData, preserving selection, scroll anchors and highlight time.
        outline.enumerateAvailableRowViews { [weak self] _, row in
          guard let self, let item = outline.item(atRow: row) as? Item,
            let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? RequestCellView
          else { return }
          self.configureStatus(cell, item: item)
        }
      }
      if parent.followLatest && (hasNewRequests || justEnabledFollow) {
        // Arrival order is independent of grouped tree order. A collapsed
        // ancestor stays collapsed and is the visible target instead.
        var item = parent.latestFlowID.flatMap { leaves[$0] }
        while let current = item {
          let row = outline.row(forItem: current)
          if row >= 0 { outline.scrollRowToVisible(row); break }
          item = current.parent
        }
      }
    }

    func observeScrolling(_ scroll: NSScrollView) {
      NotificationCenter.default.addObserver(self, selector: #selector(userScrollStarted(_:)),
        name: NSScrollView.willStartLiveScrollNotification, object: scroll)
      NotificationCenter.default.addObserver(self, selector: #selector(userScrolled(_:)),
        name: NSScrollView.didLiveScrollNotification, object: scroll)
    }

    @objc private func userScrollStarted(_ note: Notification) {
      previousUserScrollY = (note.object as? NSScrollView)?.contentView.bounds.minY ?? 0
    }

    @objc private func userScrolled(_ note: Notification) {
      guard let scroll = note.object as? NSScrollView else { return }
      let y = scroll.contentView.bounds.minY
      if y < previousUserScrollY - 0.5, parent.followLatest {
        parent.followLatest = false
        wasFollowing = false
      }
      previousUserScrollY = y
    }

    // Observe the complete session, not the filtered tree. Search, expansion and
    // response updates must not make an existing request look new again.
    private func observeRequests() -> Bool {
      guard let previous = observedSession else { return false }
      let currentIDs = parent.sessionTree.flowIDs
      let arrivals = currentIDs.subtracting(previous.flowIDs)
      let now = ProcessInfo.processInfo.systemUptime
      for id in arrivals { highlightStarted[id] = now }
      highlightStarted = highlightStarted.filter { currentIDs.contains($0.key) }
      if !highlightStarted.isEmpty, highlightTimer == nil {
        let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
          MainActor.assumeIsolated { self?.refreshHighlights() }
        }
        timer.tolerance = 0.015
        highlightTimer = timer
        RunLoop.main.add(timer, forMode: .common)
      }
      return !arrivals.isEmpty
    }

    func stopHighlighting() {
      highlightTimer?.invalidate()
      highlightTimer = nil
      highlightStarted.removeAll()
      branchHighlightStarted.removeAll()
    }

    private func intensity(for id: String?) -> CGFloat {
      guard let id, let started = highlightStarted[id] ?? branchHighlightStarted[id] else { return 0 }
      let elapsed = ProcessInfo.processInfo.systemUptime - started
      guard elapsed < highlightDuration else { return 0 }
      if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return 1 }
      // Hold briefly so a busy stream is easy to spot, then fade out gently.
      return CGFloat(min(1, (highlightDuration - elapsed) / 2))
    }

    private func refreshHighlights() {
      let now = ProcessInfo.processInfo.systemUptime
      highlightStarted = highlightStarted.filter { now - $0.value < highlightDuration }
      branchHighlightStarted = branchHighlightStarted.filter { now - $0.value < highlightDuration }
      outline?.enumerateAvailableRowViews { [weak self] rowView, row in
        guard let self, let outline = self.outline,
          let rowView = rowView as? RequestRowView else { return }
        let item = outline.item(atRow: row) as? Item
        rowView.highlightIntensity = self.intensity(for: item?.flowID ?? item?.id)
      }
      if highlightStarted.isEmpty {
        highlightTimer?.invalidate()
        highlightTimer = nil
      }
    }

    final class RequestRowView: NSTableRowView {
      var highlightIntensity: CGFloat = 0 {
        didSet { if oldValue != highlightIntensity { needsDisplay = true } }
      }

      override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard !isSelected, highlightIntensity > 0 else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.17 * highlightIntensity).setFill()
        bounds.fill()
      }

      override func drawSelection(in dirtyRect: NSRect) {
        super.drawSelection(in: dirtyRect)
        guard isSelected, highlightIntensity > 0 else { return }
        NSColor.white.withAlphaComponent(0.85 * highlightIntensity).setFill()
        NSRect(x: max(0, bounds.maxX - 5), y: bounds.minY + 2,
          width: 3, height: max(0, bounds.height - 4)).fill()
      }
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
      let identifier = NSUserInterfaceItemIdentifier("url-tree-row")
      let row = outlineView.makeView(withIdentifier: identifier, owner: self) as? RequestRowView ?? RequestRowView()
      row.identifier = identifier
      let node = item as? Item
      row.highlightIntensity = intensity(for: node?.flowID ?? node?.id)
      return row
    }

    @objc func doubleClicked(_ sender: NSOutlineView) {
      guard sender.clickedRow >= 0, let item = sender.item(atRow: sender.clickedRow) as? Item,
        item.children != nil else { return }
      if sender.isItemExpanded(item) { sender.collapseItem(item) }
      else { sender.expandItem(item) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
      menu.removeAllItems()
      guard let outline, outline.clickedRow >= 0,
        let item = outline.item(atRow: outline.clickedRow) as? Item else { return }
      guard let source = item.flowID ?? item.directoryMappingURL else { return }
      if let id = item.flowID {
        addRequestActions(to: menu, id: id)
        menu.addItem(.separator())
      }
      let remoteAction = item.flowID == nil ? #selector(mapDirectory(_:)) : #selector(mapRequest(_:))
      let canMapRemote = item.flowID == nil ? parent.onMapDirectory != nil : parent.onMap != nil
      for (title, action, enabled) in [
        ("配置响应解密…", #selector(configureDecryption(_:)), parent.onDecrypt != nil),
        ("Map Local · 本地映射…", #selector(mapLocal(_:)), parent.onMapLocal != nil),
        ("Map Remote · 远程映射…", remoteAction, canMapRemote),
      ] {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.representedObject = source
        entry.isEnabled = enabled
        menu.addItem(entry)
      }
      if let id = item.flowID, parent.onMock != nil {
        let mock = NSMenuItem(title: "从响应创建 Mock…", action: #selector(createMock(_:)), keyEquivalent: "")
        mock.target = self
        mock.representedObject = id
        menu.addItem(mock)
      }
      let recording = NSMenuItem(title: "Recording · 录制规则", action: nil, keyEquivalent: "")
      let recordingMenu = NSMenu()
      recordingMenu.autoenablesItems = false
      addRecordingItems(to: recordingMenu, source: source)
      recording.submenu = recordingMenu
      recording.isEnabled = parent.onRecording != nil
      menu.addItem(recording)
      let throttle = NSMenuItem(title: "Throttle · 全局弱网…", action: #selector(configureThrottle(_:)), keyEquivalent: "")
      throttle.target = self
      throttle.isEnabled = parent.onThrottle != nil
      menu.addItem(throttle)
    }

    private func addRequestActions(to menu: NSMenu, id: String) {
      func add(_ title: String, to targetMenu: NSMenu, action: Selector, enabled: Bool) {
        let entry = targetMenu.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.representedObject = id
        entry.isEnabled = enabled
      }
      let replay = menu.addItem(withTitle: "重发", action: nil, keyEquivalent: "")
      let replayMenu = NSMenu()
      replayMenu.autoenablesItems = false
      let allowed = parent.canReplay(id)
      add("编辑并重发…", to: replayMenu, action: #selector(editReplay(_:)), enabled: allowed && parent.onEditReplay != nil)
      add("原样重发", to: replayMenu, action: #selector(repeatRequest(_:)), enabled: allowed && parent.onRepeat != nil)
      replay.submenu = replayMenu
      replay.isEnabled = replayMenu.items.contains { $0.isEnabled }
      let copy = menu.addItem(withTitle: "复制", action: nil, keyEquivalent: "")
      let choices = NSMenu()
      choices.autoenablesItems = false
      func addCopy(_ title: String, _ option: RequestCopyOption) {
        let entry = choices.addItem(withTitle: title, action: #selector(copyRequest(_:)), keyEquivalent: "")
        entry.target = self
        entry.representedObject = id
        entry.tag = option.rawValue
      }
      let mapped = parent.hasMappedURL(id)
      addCopy(mapped ? "原始 URL" : "URL", .url)
      addCopy(mapped ? "原始请求 cURL" : "cURL", .curl)
      if mapped {
        choices.addItem(.separator())
        addCopy("最终转发 URL", .mappedURL)
        addCopy("最终转发请求 cURL", .mappedCurl)
      }
      copy.submenu = choices
      copy.isEnabled = parent.onCopy != nil
      add("标记…", to: menu, action: #selector(annotate(_:)), enabled: parent.onAnnotate != nil)
    }

    @objc private func editReplay(_ sender: NSMenuItem) {
      if let id = sender.representedObject as? String, parent.canReplay(id) { parent.onEditReplay?(id) }
    }
    @objc private func repeatRequest(_ sender: NSMenuItem) {
      if let id = sender.representedObject as? String, parent.canReplay(id) { parent.onRepeat?(id) }
    }
    @objc private func copyRequest(_ sender: NSMenuItem) {
      guard let id = sender.representedObject as? String, let option = RequestCopyOption(rawValue: sender.tag) else { return }
      parent.onCopy?(id, option)
    }
    @objc private func annotate(_ sender: NSMenuItem) {
      if let id = sender.representedObject as? String { parent.onAnnotate?(id) }
    }

    private func addRecordingItems(to menu: NSMenu, source: String) {
      for (title, action) in [
        ("加入 Recording 包含规则…", #selector(includeRecording(_:))),
        ("加入 Recording 排除规则…", #selector(excludeRecording(_:))),
      ] {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.representedObject = source
        entry.isEnabled = parent.onRecording != nil
        menu.addItem(entry)
      }
    }
    @objc private func configureDecryption(_ sender: NSMenuItem) {
      if let source = sender.representedObject as? String { parent.onDecrypt?(source) }
    }
    @objc private func createMock(_ sender: NSMenuItem) {
      if let id = sender.representedObject as? String { parent.onMock?(id) }
    }
    @objc private func mapLocal(_ sender: NSMenuItem) {
      if let source = sender.representedObject as? String { parent.onMapLocal?(source) }
    }
    @objc private func configureThrottle(_ sender: NSMenuItem) {
      parent.onThrottle?()
    }
    @objc private func includeRecording(_ sender: NSMenuItem) {
      if let source = sender.representedObject as? String { parent.onRecording?(source, true) }
    }
    @objc private func excludeRecording(_ sender: NSMenuItem) {
      if let source = sender.representedObject as? String { parent.onRecording?(source, false) }
    }

    @objc private func mapRequest(_ sender: NSMenuItem) {
      if let id = sender.representedObject as? String { parent.onMap?(id) }
    }
    @objc private func mapDirectory(_ sender: NSMenuItem) {
      if let source = sender.representedObject as? String { parent.onMapDirectory?(source) }
    }

    @objc private func excludeRequest(_ sender: NSMenuItem) {
      if let id = sender.representedObject as? String { parent.onExclude?(id) }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
      if let item = item as? Item { return item.children?.count ?? 0 }
      return roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
      if let item = item as? Item { return item.children![index] }
      return roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
      (item as? Item)?.children != nil
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
      item is Item
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
      guard !suppressSelection, let outline = notification.object as? NSOutlineView,
        outline.selectedRow >= 0, let item = outline.item(atRow: outline.selectedRow) as? Item else { return }
      selectedDirectoryID = item.flowID == nil ? item.id : nil
      if parent.selectedID != item.flowID { parent.selectedID = item.flowID }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
      guard !restoring, let item = notification.userInfo?["NSObject"] as? Item else { return }
      expandedIDs.insert(item.id)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
      guard !restoring, let item = notification.userInfo?["NSObject"] as? Item else { return }
      expandedIDs.remove(item.id)
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
      guard let item = item as? Item else { return nil }
      let identifier = NSUserInterfaceItemIdentifier("url-tree-cell")
      let cell: RequestCellView
      if let reused = outlineView.makeView(withIdentifier: identifier, owner: self) as? RequestCellView {
        cell = reused
      } else {
        cell = RequestCellView()
        cell.identifier = identifier
        let icon = NSImageView()
        let text = NSTextField(labelWithString: "")
        let mark = cell.markIcon
        mark.translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        text.translatesAutoresizingMaskIntoConstraints = false
        text.lineBreakMode = .byTruncatingTail
        text.maximumNumberOfLines = 1
        cell.addSubview(icon)
        cell.addSubview(text)
        cell.addSubview(mark)
        cell.imageView = icon
        cell.textField = text
        NSLayoutConstraint.activate([
          icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
          icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
          icon.widthAnchor.constraint(equalToConstant: 14),
          icon.heightAnchor.constraint(equalToConstant: 14),
          text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 3),
          text.trailingAnchor.constraint(equalTo: mark.leadingAnchor),
          mark.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -3),
          mark.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
          mark.heightAnchor.constraint(equalToConstant: 11),
          cell.markWidth,
          text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
      }
      let leaf = item.flowID != nil
      cell.textField?.font = leaf ? .monospacedSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 12)
      cell.textField?.stringValue = TextPreview.make(item.title, maxBytes: 512, lineBytes: 512, maxLines: 1).text
      cell.textField?.textColor = .labelColor
      configureStatus(cell, item: item)
      return cell
    }

    private func configureStatus(_ cell: RequestCellView, item: Item) {
      let state = item.flowID.map { parent.requestStates[$0] ?? .complete }
      let symbol: String
      switch state {
      case .receiving: symbol = "arrow.down.circle"
      case .interrupted: symbol = "stop.circle"
      case .failed: symbol = "exclamationmark.circle.fill"
      case .complete: symbol = "doc.text"
      case nil: symbol = item.id.hasPrefix("origin:") ? "globe" : "folder.fill"
      }
      cell.requestState = state
      cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: state?.description)
      let annotation = item.flowID.flatMap { parent.annotations[$0] }
      let favorite = annotation?.isFavorite == true
      let color = annotation?.color
      let showMark = favorite || color != nil
      cell.markWidth.constant = showMark ? 14 : 0
      cell.markIcon.isHidden = !showMark
      if showMark {
        cell.markIcon.image = NSImage(systemSymbolName: favorite ? "star.fill" : "circle.fill",
          accessibilityDescription: favorite ? "已收藏" : color?.title)
        cell.markIcon.contentTintColor = color.map { NSColor($0.tint) } ?? .systemYellow
      }
      let details = [state?.description, favorite ? "已收藏" : nil, color?.title]
        .compactMap { $0 }.joined(separator: " · ")
      cell.toolTip = (item.url ?? item.title) + (details.isEmpty ? "" : "\n" + details)
      cell.setAccessibilityHelp(details)
      cell.updateTint()
    }

    final class RequestCellView: NSTableCellView {
      let markIcon = NSImageView()
      lazy var markWidth = markIcon.widthAnchor.constraint(equalToConstant: 0)
      var requestState: RequestVisualState?
      override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateTint() }
      }
      func updateTint() {
        guard backgroundStyle != .emphasized else {
          imageView?.contentTintColor = .white
          return
        }
        switch requestState {
        case .failed: imageView?.contentTintColor = .systemRed
        case .receiving, .interrupted: imageView?.contentTintColor = .systemOrange
        case .complete: imageView?.contentTintColor = .secondaryLabelColor
        case nil: imageView?.contentTintColor = .systemBlue
        }
      }
    }
  }
}
