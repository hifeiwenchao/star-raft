import AppKit
import CaptureCore
import UniformTypeIdentifiers

extension AppStore {
  func createMock(from id: String) {
    guard let flow = flows.first(where: { $0.id == id }), flow.webSocket == nil,
      flow.endedAt != nil, flow.statusCode != nil else {
      notice = "请选择一条已收到响应的 HTTP 请求。"
      return
    }
    let captured = ResponseMockTemplate.captured(from: flow)
    let choices = [captured].compactMap { $0 } + ResponseMockTemplate.scenarios
    let panel = NSSavePanel()
    panel.title = "保存 Mock 响应"
    if captured == nil { panel.message = "原始正文未完整保留，可选择模拟场景。" }
    let selector = MockScenarioSelector(panel: panel, choices: choices)
    guard panel.runModal() == .OK, let url = panel.url else { return }
    let template = selector.selection
    do {
      let rule = LocalMappingRule(fromURL: flow.url, filePath: url.path,
        statusCode: template.statusCode, contentType: template.contentType)
      try ProxySettings(localMappings: [rule]).validate()
      try template.data.write(to: url, options: .atomic)
      pendingLocalMapping = rule
      proxySettingsPage = 2
      showProxySettings = true
    } catch { notice = "保存 Mock 失败：" + error.localizedDescription }
  }
}

@MainActor
private final class MockScenarioSelector: NSObject {
  private let choices: [ResponseMockTemplate]
  private let control = NSPopUpButton()
  private let panel: NSSavePanel
  private var suggestedName: String?
  var selection: ResponseMockTemplate { choices[control.indexOfSelectedItem] }

  init(panel: NSSavePanel, choices: [ResponseMockTemplate]) {
    self.panel = panel
    self.choices = choices
    super.init()
    control.addItems(withTitles: choices.map(\.title))
    control.target = self
    control.action = #selector(selectScenario)
    let stack = NSStackView(views: [NSTextField(labelWithString: "响应场景"), control])
    stack.orientation = .horizontal
    stack.spacing = 8
    stack.frame.size = stack.fittingSize
    panel.accessoryView = stack
    selectScenario()
  }

  @objc private func selectScenario() {
    let mime = selection.contentType.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces)
    let type = UTType(mimeType: mime)
    let name = selection.filenameStem + "." + (type?.preferredFilenameExtension ?? "bin")
    if suggestedName == nil || panel.nameFieldStringValue == suggestedName { panel.nameFieldStringValue = name }
    suggestedName = name
  }
}
