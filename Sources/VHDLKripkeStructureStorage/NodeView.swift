import Foundation
import VHDLKripkeStructures

/// A view representation of a `Node` with an associated unique identifier.
public struct NodeView: Equatable, Hashable, Codable, Sendable {
    /// The ID of the node in the storage.
    public let id: UUID

    /// The node associated with this view.
    public let node: Node

    /// Create a node view.
    /// - Parameters:
    ///   - id: The ID of the node in the storage.
    ///   - node: The node associated with this view.
    @inlinable
    public init(id: UUID, node: Node) {
        self.id = id
        self.node = node
    }
}
