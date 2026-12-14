import Foundation
import VHDLKripkeStructures

/// An edge that has been stored within a ``KripkeStructureStore``.
public struct StoreEdge: Equatable, Hashable, Codable, Sendable {
    /// The ID of the target node.
    ///
    /// - SeeAlso: ``Node``.
    public let target: UUID

    /// The cost associated with traversing this edge.
    public let cost: Cost

    /// Creates a new stored edge.
    /// - Parameters:
    ///   - target: The ID of the target node.
    ///   - cost: The cost associated with traversing this edge.
    @inlinable
    public init(target: UUID, cost: Cost) {
        self.target = target
        self.cost = cost
    }
}
