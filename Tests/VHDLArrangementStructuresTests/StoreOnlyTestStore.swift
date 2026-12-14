import Foundation
import VHDLKripkeStructures
import VHDLKripkeStructureStorage

/// Rejects whole-graph reads and input mutation while forwarding permitted traversal operations.
struct StoreOnlyTestStore: KripkeStructureStore {
    /// The backing graph used for setup and post-build verification.
    let backing: InMemoryStore
    /// Whether this wrapper represents an immutable component input.
    let isInput: Bool

    /// Forward component node counts.
    var nodeCount: Int {
        get async throws {
            try self.read()
            return try await self.backing.nodeCount
        }
    }

    /// Forward component edge counts.
    var edgeCount: Int {
        get async throws {
            try self.read()
            return try await self.backing.edgeCount
        }
    }

    /// Forward component initial-node counts.
    var initialNodeCount: Int {
        get async throws {
            try self.read()
            return try await self.backing.initialNodeCount
        }
    }

    /// The minimum energy.
    var minimumEnergy: ScientificQuantity {
        get async throws {
            try self.read()
            return try await self.backing.minimumEnergy
        }
    }

    /// The mimnimum time.
    var minimumTime: ScientificQuantity {
        get async throws {
            try self.read()
            return try await self.backing.minimumTime
        }
    }

    /// Verify the operation is a point read from a component.
    private func read() throws {
        guard self.isInput else {
            throw StorageError.invalidInput(message: "Output reads are forbidden during folding.")
        }
    }

    /// Verify the operation mutates the output, not a component.
    private func write() throws {
        guard !self.isInput else {
            throw StorageError.invalidInput(message: "Component mutation is forbidden.")
        }
    }

    /// Retrieve the number of edges for a given node.
    func edgeCount(node: UUID) async throws -> Int {
        try self.read()
        return try await self.backing.edgeCount(node: node)
    }

    /// Retrieve the number of edges for the given nodes.
    func edgeCount(nodes: [UUID]) async throws -> [Int] {
        try self.read()
        return try await self.backing.edgeCount(nodes: nodes)
    }

    /// Forward point adjacency reads.
    func edges(node: UUID) async throws -> EdgePage {
        try self.read()
        return try await self.backing.edges(node: node)
    }

    /// Forward batched point adjacency reads.
    func edges(nodes: [UUID]) async throws -> [EdgePage] {
        try self.read()
        return try await self.backing.edges(nodes: nodes)
    }

    /// Reject whole-graph adjacency traversal.
    func edges(after cursor: StoreCursor?, limit: Int) async throws -> StorePage<EdgePage> {
        throw StorageError.invalidInput(message: "Whole-graph edge reads are forbidden.")
    }

    /// Forward component membership checks.
    func exists(node: Node) async throws -> Bool {
        try self.read()
        return try await self.backing.exists(node: node)
    }

    /// Forward component identity lookup.
    func id(node: Node) async throws -> UUID? {
        try self.read()
        return try await self.backing.id(node: node)
    }

    /// Forward batched component identity lookup.
    func ids(nodes: [Node]) async throws -> [UUID?] {
        try self.read()
        return try await self.backing.ids(nodes: nodes)
    }

    /// Forward component initial-node pages.
    func initialNodes(after cursor: StoreCursor?, limit: Int) async throws -> StorePage<NodeView> {
        try self.read()
        return try await self.backing.initialNodes(after: cursor, limit: limit)
    }

    /// Forward component initial membership checks.
    func isInitial(node: UUID) async throws -> Bool {
        try self.read()
        return try await self.backing.isInitial(node: node)
    }

    /// Forward point component payload reads.
    func nodes(ids: [UUID]) async throws -> [NodeView] {
        try self.read()
        return try await self.backing.nodes(ids: ids)
    }

    /// Forward component point-node reads.
    func node(id: UUID) async throws -> NodeView {
        try self.read()
        return try await self.backing.node(id: id)
    }

    /// Reject component and output whole-graph node traversal.
    func nodes(after cursor: StoreCursor?, limit: Int) async throws -> StorePage<NodeView> {
        throw StorageError.invalidInput(message: "Whole-graph node reads are forbidden.")
    }

    /// Reject graph-valued adapters during native store folding.
    func load(structure: KripkeStructure) async throws {
        throw StorageError.invalidInput(message: "Graph materialization adapters are forbidden.")
    }

    /// Forward output node insertion.
    func addNode(node: Node) async throws -> UUID {
        try self.write()
        return try await self.backing.addNode(node: node)
    }

    /// Forward stable output node insertion.
    func addNode(node: Node, withID id: UUID) async throws {
        try self.write()
        try await self.backing.addNode(node: node, withID: id)
    }

    /// Forward output batch insertion.
    func addNodes(nodes: [Node]) async throws -> [NodeView] {
        try self.write()
        return try await self.backing.addNodes(nodes: nodes)
    }

    /// Forward atomic output graph batches.
    func addNodesAndEdges(nodes: [Node], edges: [[Edge]]) async throws -> [NodeView] {
        try self.write()
        return try await self.backing.addNodesAndEdges(nodes: nodes, edges: edges)
    }

    /// Forward output adjacency writes.
    func addEdges(node: UUID, edges: [Edge]) async throws -> [NodeView] {
        try self.write()
        return try await self.backing.addEdges(node: node, edges: edges)
    }

    /// Forward output adjacency batches.
    func addEdges(nodes: [UUID], edges: [[Edge]]) async throws -> [[NodeView]] {
        try self.write()
        return try await self.backing.addEdges(nodes: nodes, edges: edges)
    }

    /// Forward output initial markers.
    func makeInitial(node: UUID) async throws {
        try self.write()
        try await self.backing.makeInitial(node: node)
    }

    /// Forward output initial-marker batches.
    func makeInitial(nodes: [UUID]) async throws {
        try self.write()
        try await self.backing.makeInitial(nodes: nodes)
    }

    /// Forward output reset.
    func reset() async throws {
        try self.write()
        try await self.backing.reset()
    }
}
