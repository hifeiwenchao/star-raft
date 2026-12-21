import CaptureCore
import SwiftUI

struct RequestFiltersView: View {
  @EnvironmentObject private var store: AppStore
  @State private var showingFilters = false

  @AppStorage("savedCaptureFilters") private var saved = ""
  private var activeCount: Int {
    [!store.protocolFilter.isEmpty, !store.methodFilter.isEmpty, !store.statusFilter.isEmpty,
     !store.hostFilter.isEmpty, store.annotationFilter != .all].filter { $0 }.count
  }

  var body: some View {
    HStack(spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("搜索请求", text: $store.search)
          .textFieldStyle(.plain)
          .help("组合搜索 method:POST status:>=400 duration:>1s size:>1mb body:关键词 json:data.id topic:device/+/status -host:example.org regex:路径")
        if !store.search.isEmpty {
          Button { store.search = "" } label: { Image(systemName: "xmark.circle.fill") }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help("清除搜索").accessibilityLabel("清除搜索")
        }
      }
      .padding(.horizontal, 8).frame(height: 28)
      .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
      .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(store.search.isEmpty ? Color.primary.opacity(0.1) : Color.accentColor.opacity(0.6)))

      Menu {
        Button("仅异常") { store.search = "is:error" }
        Button("隐藏静态资源") { store.search = "-is:static" }
        Button("命中 Mock") { store.search = "is:mock" }
        Button("命中 Rewrite") { store.search = "is:rewrite" }
        Button("命中断点") { store.search = "is:breakpoint" }
        if let host = store.selectedFlow?.host, !host.isEmpty {
          Button("排除选中域名") { store.search = "-host:" + host }
        }
        Button("慢请求") { store.search = "duration:>1s" }
        Button("MQTT 发布") { store.search = "topic:#" }
        Divider()
        Button("保存当前搜索到本机") {
          saved = ([store.search] + saved.components(separatedBy: "\n").filter { !$0.isEmpty && $0 != store.search }).prefix(15).joined(separator: "\n")
        }.disabled(store.search.isEmpty)
        ForEach(saved.split(separator: "\n").map(String.init), id: \.self) { term in
          Button(term) { store.search = term }
        }
        Button("清空已保存搜索") { saved = "" }
      } label: { Image(systemName: "bookmark") }.fixedSize()
      Button { showingFilters.toggle() } label: {
        HStack(spacing: 4) {
          Image(systemName: "line.3.horizontal.decrease.circle")
          Text("筛选")
          if activeCount > 0 { Text("\(activeCount)").bold().monospacedDigit() }
        }
        .foregroundStyle(activeCount == 0 ? Color.primary : Color.accentColor)
      }
      .controlSize(.small).fixedSize()
      .accessibilityLabel("请求筛选").accessibilityValue("已启用 \(activeCount) 项")
      .popover(isPresented: $showingFilters, arrowEdge: .bottom) { filterPanel }
    }
    .font(.system(size: 12)).padding(.horizontal, 8).padding(.vertical, 6)
  }

  private var filterPanel: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("请求筛选").font(.headline)
      Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
        GridRow {
          Text("协议")
          Picker("协议", selection: $store.protocolFilter) {
            Text("全部协议").tag("")
            Text("HTTP").tag("http")
            Text("WebSocket").tag("websocket")
            Text("MQTT（含 WebSocket）").tag("mqtt")
          }
        }
        GridRow {
          Text("方法")
          Picker("方法", selection: $store.methodFilter) {
            Text("全部方法").tag("")
            ForEach(store.methodOptions, id: \.self) { method in
              Text(verbatim: TextPreview.make(method, maxBytes: 32, lineBytes: 32).text).tag(method)
            }
          }
        }
        GridRow {
          Text("状态")
          Picker("状态", selection: $store.statusFilter) {
            Text("全部状态").tag("")
            ForEach(["2xx", "3xx", "4xx", "5xx", "失败", "网络错误", "进行中", "记录中断"], id: \.self) { Text($0).tag($0) }
          }
        }
        GridRow {
          Text("域名")
          TextField("输入完整或部分域名", text: $store.hostFilter).accessibilityLabel("域名")
        }
        GridRow {
          Text("标记")
          CaptureAnnotationFilterPicker()
        }
      }.labelsHidden().pickerStyle(.menu)
      Divider()
      HStack {
        Button("重置筛选") {
          store.protocolFilter = ""
          store.methodFilter = ""
          store.statusFilter = ""
          store.hostFilter = ""
          store.annotationFilter = .all
        }.disabled(activeCount == 0)
        Spacer()
        Button("完成") { showingFilters = false }.keyboardShortcut(.defaultAction)
      }
    }.padding(14).frame(width: 260)
  }
}
