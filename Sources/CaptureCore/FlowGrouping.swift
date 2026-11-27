public struct FlowDomainGroup: Identifiable {
  public let id: String
  public let host: String
  public var flows: [CaptureFlow]

  public init(host: String, flows: [CaptureFlow]) {
    self.id = host.lowercased()
    self.host = host.lowercased()
    self.flows = flows
  }
}

public enum FlowGrouping {
  /// Groups references to captured flows without inspecting or hashing their bodies.
  public static func groups(for flows: [CaptureFlow]) -> [FlowDomainGroup] {
    var groups: [FlowDomainGroup] = []
    var indices: [String: Int] = [:]
    for flow in flows {
      let host = flow.host.lowercased()
      if let index = indices[host] {
        groups[index].flows.append(flow)
      } else {
        indices[host] = groups.count
        groups.append(FlowDomainGroup(host: host, flows: [flow]))
      }
    }
    return groups
  }
}
