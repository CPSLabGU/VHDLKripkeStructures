import VHDLKripkeStructures

/// A view representing an outgoing edge from a source node to a target node.
public struct EdgeView: Equatable, Hashable, Codable, Sendable {
    /// The target node of the edge.
    public let target: NodeView

    /// The cost associated with traversing this edge.
    public let cost: Cost

    /// Creates a new edge view.
    /// - Parameters:
    ///   - target: The target node.
    ///   - cost: The cost associated with traversing this edge.
    @inlinable
    public init(target: NodeView, cost: Cost) {
        self.target = target
        self.cost = cost
    }
}
