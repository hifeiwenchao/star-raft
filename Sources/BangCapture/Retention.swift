import CaptureCore
import SwiftUI

struct Retention {
  var rows = 5000, body = 64, count = 2000, perFlow = 8, total = 32
  static func load(_ defaults: UserDefaults) -> Self {
    guard let a = defaults.array(forKey: "captureLimits") as? [Int], a.count == 5,
      (100...20000).contains(a[0]), (4...128).contains(a[1]), (50...10000).contains(a[2]),
      (1...16).contains(a[3]), (a[3]...64).contains(a[4]) else { return Self() }
    return Self(rows: a[0], body: a[1], count: a[2], perFlow: a[3], total: a[4])
  }
  var store: FlowStore {
    FlowStore(maxCount: rows, maxRetainedBodyBytes: body << 20, maxSocketMessages: count,
      maxSocketBytesPerFlow: perFlow << 20, maxRetainedSocketBytes: total << 20)
  }
}

struct RetentionPanel: View {
  @EnvironmentObject var store: AppStore
  @Environment(\.dismiss) var dismiss
  @State var limits: Retention
  var body: some View {
    Form {
      HStack {
        Button("轻量") { limits = Retention(rows: 500, body: 16, count: 100, perFlow: 1, total: 4) }
        Button("标准") { limits = Retention() }
        Button("大容量") { limits = Retention(rows: 10000, body: 96, count: 5000, perFlow: 16, total: 64) }
      }
      Stepper("请求上限  \(limits.rows)", value: $limits.rows, in: 100...20000, step: 100)
      Stepper("正文  \(limits.body) MiB", value: $limits.body, in: 4...128, step: 4)
      Stepper("单连接消息  \(limits.count) 条", value: $limits.count, in: 50...10000, step: 50)
      Stepper("单连接容量  \(limits.perFlow) MiB", value: $limits.perFlow, in: 1...16)
      Stepper("消息总容量  \(limits.total) MiB", value: $limits.total, in: 1...64)
      Text("下次清空全部请求或重启生效。会话文件上限 128 MiB，大容量时请及时分批保存。")
        .font(.caption).foregroundStyle(.secondary)
      if limits.total < limits.perFlow { Text("总容量不能小于单连接容量").foregroundStyle(.red) }
      HStack {
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("保存") { store.configure(limits); dismiss() }.disabled(limits.total < limits.perFlow).keyboardShortcut(.defaultAction)
      }
    }.padding(24).frame(width: 430)
  }
}
