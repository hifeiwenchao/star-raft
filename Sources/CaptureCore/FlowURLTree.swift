import Foundation

public struct FlowURLNode: Identifiable {
  public let id: String
  public let title: String
  public let flow: CaptureFlow?
  public let children: [FlowURLNode]?
  public let requestCount: Int

  /// A directory rule covers descendants of the displayed destination path.
  public var directoryMappingURL: String? {
    guard flow == nil else { return nil }
    let prefix = id.hasPrefix("origin:") ? "origin:" : "directory:"
    guard id.hasPrefix(prefix) else { return nil }
    let location = String(id.dropFirst(prefix.count))
    return location + "/" + "*"
  }

  public init(id: String, title: String, flow: CaptureFlow?, children: [FlowURLNode]?, requestCount: Int) {
    self.id = id
    self.title = title
    self.flow = flow
    self.children = children
    self.requestCount = requestCount
  }
}

public enum FlowURLTree {
  private final class Branch {
    let id: String
    let title: String
    let flow: CaptureFlow?
    var children: [Branch] = []
    var directories: [String: Branch] = [:]
    var requestCount = 0

    init(id: String, title: String, flow: CaptureFlow? = nil) {
      self.id = id
      self.title = title
      self.flow = flow
    }

    func node() -> FlowURLNode {
      FlowURLNode(id: id, title: title, flow: flow,
        children: flow == nil ? children.map { $0.node() } : nil, requestCount: requestCount)
    }
  }

  /// Retains input order and individual request identity; never inspects payloads.
  public static func nodes(for flows: [CaptureFlow], counts: [String: Int] = [:]) -> [FlowURLNode] {
    var roots: [Branch] = []
    var origins: [String: Branch] = [:]
    for flow in flows {
      let components = URLComponents(string: flow.effectiveURL)
      let scheme = (components?.scheme ?? flow.scheme).lowercased()
      var host = (components?.host ?? flow.host).lowercased()
      if host.contains(":"), !host.hasPrefix("[") { host = "[" + host + "]" }
      let port = components?.port
      let defaultPort = scheme == "https" ? 443 : scheme == "http" ? 80 : nil
      let origin = scheme + "://" + host + (port != nil && port != defaultPort ? ":\(port!)" : "")
      let root: Branch
      if let existing = origins[origin] {
        root = existing
      } else {
        root = Branch(id: "origin:" + origin, title: origin)
        origins[origin] = root
        roots.append(root)
      }
      root.requestCount += 1
      let encodedPath = components?.percentEncodedPath ?? flow.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
      var segments = encodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
      if segments.first == "" { segments.removeFirst() }
      if segments.isEmpty { segments = [""] }
      let directoryCount = min(31, max(0, segments.count - 1))
      var parent = root
      var path = ""
      for segment in segments.prefix(directoryCount) {
        path += "/" + segment
        let directory: Branch
        if let existing = parent.directories[path] {
          directory = existing
        } else {
          directory = Branch(id: "directory:" + origin + path, title: segment.isEmpty ? "/" : segment)
          parent.directories[path] = directory
          parent.children.append(directory)
        }
        directory.requestCount += 1
        parent = directory
      }
      let remainder = segments.dropFirst(directoryCount).joined(separator: "/")
      let query = components?.percentEncodedQuery.map { "?" + $0 } ?? ""
      // Cached navigation must not retain old payloads after FlowStore releases them.
      // Selection and actions resolve the current flow by ID in AppStore.
      var navigationFlow = flow
      navigationFlow.requestBody = nil
      navigationFlow.responseBody = nil
      navigationFlow.requestHeaders = []
      navigationFlow.responseHeaders = []
      navigationFlow.socketMessages = nil
      let prefix = counts[flow.id].map { "×\($0)  " } ?? ""
      let leaf = Branch(id: "flow:" + flow.id, title: prefix + (remainder.isEmpty ? "/" : remainder) + query, flow: navigationFlow)
      leaf.requestCount = 1
      parent.children.append(leaf)
    }
    return roots.map { $0.node() }
  }
}
