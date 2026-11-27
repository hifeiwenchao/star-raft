import XCTest
@testable import CaptureCore

final class NoticePresentationTests: XCTestCase {
  func testOnlyKnownCompletedActionsDismissAutomatically() {
    for text in ["代理规则已保存，将应用于新请求。", "已导出 2 条请求至 test.har。", "已保存 2 条记录至 test.starraft。", "已保存正文至 body.txt。", "已保存已捕获的部分正文至 body.bin。", "已打开 20 条记录。"] {
      let notice = NoticePresentation.presentation(for: text)
      XCTAssertEqual(notice.severity, .success, text)
      XCTAssertEqual(notice.autoDismissAfter, 4, text)
    }
  }

  func testErrorsProxyWarningsAndUnknownMessagesStayVisible() {
    for text in ["代理已停止。请关闭手机的手动代理，以恢复正常联网。", "系统代理恢复失败：权限不足", "保存会话失败：无法写入", "已开启本机 HTTP/HTTPS 抓包。首次 HTTPS 需要信任 CA。", "请先开始抓包，生成本机 CA 后再安装。", "已保留当前系统代理，星舟停止接管。", "未知提示"] {
      XCTAssertNil(NoticePresentation.presentation(for: text).autoDismissAfter, text)
    }
    XCTAssertEqual(NoticePresentation.presentation(for: "正在导出 5 条请求…").severity, .information)
  }
}
