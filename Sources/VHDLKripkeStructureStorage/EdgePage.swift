import VHDLKripkeStructures

/// An ordered outgoing edge list associated with its source node.
public struct EdgePage: Equatable, Hashable, Codable, Sendable {

    /// The source node.
    public let node: NodeView

    /// The source node's outgoing edges, in transition order.
    public let edges: [EdgeView]
    /// Create an edge view for a source node and its outgoing edges.
    @inlinable
    public init(node: NodeView, edges: [EdgeView]) {
        self.node = node
        self.edges = edges
    }
}
