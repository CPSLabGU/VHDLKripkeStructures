import Foundation
import VHDLKripkeStructures

/// An ordered outgoing edge list associated with its source node.
public struct EdgeView: Equatable, Hashable, Codable, Sendable {

    /// The source node.
    public let node: Node

    /// The identifier of the source node in the store.
    public let nodeId: UUID

    /// The source node's outgoing edges, in transition order.
    public let edges: [Edge]
    /// Create an edge view for a source node and its outgoing edges.
    @inlinable
    public init(node: Node, nodeId: UUID, edges: [Edge]) {
        self.node = node
        self.nodeId = nodeId
        self.edges = edges
    }
}
