import VHDLKripkeStructures

/// One source adjacency list in an indexed insertion batch.
@usableFromInline
package struct SQLiteBatchAdjacency: Sendable {
    /// The source node, either stored or incoming.
    @usableFromInline package let source: SQLiteBatchEndpoint
    /// The target nodes, either stored or incoming.
    @usableFromInline package let targets: [SQLiteBatchEndpoint]
    /// The cost shared by this source list.
    @usableFromInline package let cost: Cost

    /// Create an adjacency list for indexed batch insertion.
    @inlinable
    package init(source: SQLiteBatchEndpoint, targets: [SQLiteBatchEndpoint], cost: Cost) {
        self.source = source
        self.targets = targets
        self.cost = cost
    }
}
