import Foundation
import VHDLKripkeStructures

public protocol KripkeStructureStore: Sendable {

    func addEdges(node: UUID, edges: [Edge]) async throws

    func addEdges(nodes: [UUID], edges: [[Edge]]) async throws

    func addNode(node: Node) async throws -> UUID

    func addNodes(nodes: [Node]) async throws -> [UUID]

    func addNodesAndEdges(nodes: [Node], edges: [[Edge]]) async throws -> [UUID]

    func edges(node: UUID) async throws -> [Edge]

    func edges(nodes: [UUID]) async throws -> [[Edge]]

    /// Read source edge lists in a stable order, continuing after `cursor` when provided.
    ///
    /// Implementations must reject non-positive limits and cursors from another store or query.
    func edges(after cursor: StoreCursor?, limit: Int) async throws -> StorePage<EdgeView>

    func exists(node: Node) async throws -> Bool

    func id(node: Node) async throws -> UUID?

    func ids(nodes: [Node]) async throws -> [UUID?]

    /// Read initial nodes in a stable order, continuing after `cursor` when provided.
    ///
    /// Implementations must reject non-positive limits and cursors from another store or query.
    func initialNodes(after cursor: StoreCursor?, limit: Int) async throws -> StorePage<Node>

    func makeInitial(node: UUID) async throws

    func makeInitial(nodes: [UUID]) async throws

    func nodes(ids: [UUID]) async throws -> [Node]

    /// Read nodes in a stable order, continuing after `cursor` when provided.
    ///
    /// Implementations must reject non-positive limits and cursors from another store or query.
    func nodes(after cursor: StoreCursor?, limit: Int) async throws -> StorePage<Node>

    func reset() async throws

}
