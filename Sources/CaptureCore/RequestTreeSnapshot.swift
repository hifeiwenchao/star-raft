import Foundation

/// Immutable navigation data. Object identity tells the outline when its hierarchy changed.
public final class RequestTreeSnapshot {
  public let roots: [FlowURLNode]
  public let flowIDs: Set<String>
  public let nodeIDs: Set<String>

  public init(flows: [CaptureFlow], counts: [String: Int] = [:]) {
    roots = FlowURLTree.nodes(for: flows, counts: counts)
    flowIDs = Set(flows.map(\.id))
    var ids = Set<String>()
    func collect(_ node: FlowURLNode) {
      ids.insert(node.id)
      node.children?.forEach(collect)
    }
    roots.forEach(collect)
    nodeIDs = ids
  }
}
