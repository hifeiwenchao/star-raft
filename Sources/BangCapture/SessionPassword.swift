import AppKit
import CaptureCore

extension AppStore {
  func sessionPassword(creating: Bool) -> String? {
    let alert = NSAlert()
    alert.messageText = creating ? "为会话设置密码" : "打开加密会话"
    alert.informativeText = creating ? "至少 8 个字符。密码无法找回。加密会话暂停自动恢复，密码不会保存。" : "请输入保存此文件时设置的密码。"
    let first = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 290, height: 24))
    let confirm = NSSecureTextField(frame: first.frame)
    first.placeholderString = "密码"
    confirm.placeholderString = "确认密码"
    let stack = NSStackView(views: creating ? [first, confirm] : [first])
    stack.orientation = .vertical
    stack.frame = NSRect(x: 0, y: 0, width: 290, height: creating ? 60 : 26)
    alert.accessoryView = stack
    alert.window.initialFirstResponder = first
    alert.addButton(withTitle: "继续")
    alert.addButton(withTitle: "取消")
    while alert.runModal() == .alertFirstButtonReturn {
      if !creating || (first.stringValue.count >= 8 && first.stringValue.utf8.elementsEqual(confirm.stringValue.utf8)) { return first.stringValue }
      alert.informativeText = "请确认两次密码一致，且至少 8 个字符。"
    }
    return nil
  }
}
