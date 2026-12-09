import CaptureCore
import SwiftUI

/// Fixed three-row layout; changing a filter never changes the sidebar height.
struct RequestFiltersView: View {
  @EnvironmentObject private var store: AppStore

  private var hasFilters: Bool {
    store.annotationFilter != .all || !store.protocolFilter.isEmpty || !store.methodFilter.isEmpty
      || !store.statusFilter.isEmpty || !store.hostFilter.isEmpty
  }

  var body: some View {
    VStack(spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("搜索域名、路径、方法、状态码", text: $store.search)
          .textFieldStyle(.plain)
        if !store.search.isEmpty {
          Button { store.search = "" } label: { Image(systemName: "xmark.circle.fill") }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help("清除搜索").accessibilityLabel("清除搜索")
        }
      }
      .padding(.horizontal, 8).frame(height: 28)
      .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
      .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(store.search.isEmpty ? Color.primary.opacity(0.1) : Color.accentColor.opacity(0.6)))

      HStack(spacing: 6) {
        RequestFilterMenu(title: "协议", selection: $store.protocolFilter,
          options: [("", "全部协议"), ("http", "HTTP"), ("websocket", "WebSocket"), ("mqtt", "MQTT / WS")])
        RequestFilterMenu(title: "方法", selection: $store.methodFilter,
          options: [("", "全部方法")] + store.methodOptions.map { ($0, TextPreview.make($0, maxBytes: 32, lineBytes: 32).text) })
        RequestFilterMenu(title: "状态", selection: $store.statusFilter,
          options: [("", "全部状态")] + ["2xx", "3xx", "4xx", "5xx", "失败", "进行中"].map { ($0, $0) })
      }

      HStack(spacing: 6) {
        CaptureAnnotationFilterMenu()
        Image(systemName: "globe").foregroundStyle(.secondary)
        TextField("限定域名（可输入部分名称）", text: $store.hostFilter)
          .textFieldStyle(.plain).frame(minWidth: 0)
        Button {
          store.protocolFilter = ""
          store.methodFilter = ""
          store.statusFilter = ""
          store.hostFilter = ""
          store.annotationFilter = .all
        } label: {
          Image(systemName: "arrow.counterclockwise").frame(width: 18, height: 20).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.secondary)
          .disabled(!hasFilters).opacity(hasFilters ? 1 : 0.35)
          .help("重置协议、方法、状态和域名筛选").accessibilityLabel("重置组合筛选")
      }
      .padding(.horizontal, 8).frame(height: 26)
      .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 5))
      .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(store.hostFilter.isEmpty ? Color.clear : Color.accentColor.opacity(0.6)))
    }
    .font(.system(size: 11))
    .padding(10)
  }
}

private struct RequestFilterMenu: View {
  let title: String
  @Binding var selection: String
  let options: [(value: String, title: String)]
  private var selectedTitle: String { options.first { $0.value == selection }?.title ?? selection }

  var body: some View {
    Menu {
      ForEach(options.indices, id: \.self) { index in
        Button {
          selection = options[index].value
        } label: {
          if options[index].value == selection {
            Label(options[index].title, systemImage: "checkmark")
          } else { Text(options[index].title) }
        }
      }
    } label: {
      Text(selectedTitle).lineLimit(1).truncationMode(.tail)
    }
    .menuStyle(.borderlessButton).menuIndicator(.visible).controlSize(.small)
    .padding(.horizontal, 6)
    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 25, maxHeight: 25)
    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
    .foregroundStyle(selection.isEmpty ? Color.primary : Color.accentColor)
    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(selection.isEmpty ? Color.clear : Color.accentColor.opacity(0.5)))
    .help("\(title)：\(selectedTitle)")
    .accessibilityLabel(title).accessibilityValue(selectedTitle)
  }
}
