import CaptureCore
import SwiftUI
import UniformTypeIdentifiers

struct JSONGridView: View {
  let text: String
  @State private var path = ""
  @State private var query = ""
  @State private var sort: String?
  @State private var ascending = true
  @State private var grid: JSONGrid?
  @State private var error = ""
  @State private var visible: [Int] = []
  private struct Key: Equatable { let text: String, path: String, query: String, sort: String?, ascending: Bool }
  var body: some View {
    VStack(spacing: 4) {
      HStack {
        TextField("数组路径，根数组留空，如 data.items", text: $path)
        TextField("筛选行", text: $query)
        Text("\(visible.count) 行")
        Button("导出 CSV") { export() }.disabled(visible.isEmpty)
      }.padding(.horizontal, 6)
      if let grid {
        ScrollView([.horizontal, .vertical]) {
          LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
            Section {
              ForEach(visible, id: \.self) { index in
                HStack(spacing: 4) {
                  ForEach(grid.columns, id: \.self) { name in
                    let value = grid.rows[index][name] ?? ""
                    Text(verbatim: value).lineLimit(1).frame(width: 160, alignment: .leading).help(value).textSelection(.enabled)
                  }
                }.padding(4).background(index.isMultiple(of: 2) ? Color.secondary.opacity(0.07) : .clear)
              }
            } header: {
              HStack(spacing: 4) {
                ForEach(grid.columns, id: \.self) { name in
                  Button {
                    ascending = sort == name ? !ascending : true
                    sort = name
                  } label: {
                    Text(verbatim: name + (sort == name ? ascending ? " ↑" : " ↓" : "")).lineLimit(1).frame(width: 160, alignment: .leading)
                  }.buttonStyle(.plain)
                }
              }.padding(4).background(.bar)
            }
          }.font(.caption)
        }
      } else { Text(error).foregroundStyle(.secondary).frame(maxHeight: .infinity) }
    }.task(id: Key(text: text, path: path, query: query, sort: sort, ascending: ascending)) {
      let input = text, key = path, filter = query, column = sort, order = ascending
      do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
      let result = await Task.detached {
        let grid = JSONGrid(input, path: key)
        return (grid, grid?.indices(query: filter, column: column, ascending: order) ?? [])
      }.value
      guard !Task.isCancelled else { return }
      grid = result.0; visible = result.1
      error = "请输入对象数组路径，最多 2 万行、128 列、50 万个单元格。"
    }
  }
  private func export() {
    guard let grid else { return }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.commaSeparatedText]
    panel.nameFieldStringValue = "table.csv"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    let rows = visible
    Task {
      do { try await Task.detached { try grid.csv(rows).write(to: url, atomically: true, encoding: .utf8) }.value }
      catch { NSAlert(error: error).runModal() }
    }
  }
}
