import Foundation
import Testing
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLParsing

// swiftlint:disable file_length

/// Backends that should run the shared store contract tests.
private enum StoreBackend: String, CaseIterable, Sendable {
    /// The in-memory implementation of the storage contract.
    case inMemory

    /// The SQLite implementation of the storage contract.
    case sqlite

    /// Create a fresh instance of this backend.
    func makeStore() async throws -> any KripkeStructureStore {
        switch self {
        case .inMemory:
            return InMemoryStore()
        case .sqlite:
            return try SQLiteStore()
        }
    }
}

/// Tests for the public storage contract, shared by every backend.
@Suite
struct KripkeStructureStoreTests {  // swiftlint:disable:this type_body_length

    /// Create a node with a unique integer property value.
    private func makeNode(_ value: Int) throws -> Node {
        let state = try #require(VariableName(rawValue: "State"))
        let property = try #require(VariableName(rawValue: "Value"))
        return Node(
            type: .read,
            currentState: state,
            executeOnEntry: true,
            nextState: state,
            properties: [property: .integer(value: value)]
        )
    }

    /// Create an edge with a predictable cost.
    private func makeEdge(target: Node, cost: UInt = 1) -> Edge {
        Edge(
            target: target,
            cost: Cost(
                time: ScientificQuantity(coefficient: cost, exponent: 0),
                energy: ScientificQuantity(coefficient: 0, exponent: 0)
            )
        )
    }

    @Test("Minimum edge costs track inserts and reset.", arguments: StoreBackend.allCases)
    fileprivate func testMinimumCosts(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        await #expect(throws: StorageError.self) { try await store.minimumEnergy }
        await #expect(throws: StorageError.self) { try await store.minimumTime }

        let source = try makeNode(1)
        let target = try makeNode(2)
        let sourceID = try await store.addNode(node: source)
        let first = Edge(
            target: target,
            cost: Cost(
                time: ScientificQuantity(coefficient: 2, exponent: 1),
                energy: ScientificQuantity(coefficient: 3, exponent: -1)
            )
        )
        let second = Edge(
            target: source,
            cost: Cost(
                time: ScientificQuantity(coefficient: 4, exponent: -1),
                energy: ScientificQuantity(coefficient: 5, exponent: 0)
            )
        )
        _ = try await store.addEdges(node: sourceID, edges: [first, second, first])
        #expect(try await store.minimumEnergy == first.cost.energy)
        #expect(try await store.minimumTime == second.cost.time)

        let zero = Edge(target: target, cost: Cost(time: .zero, energy: .zero))
        _ = try await store.addEdges(node: sourceID, edges: [zero])
        #expect(try await store.minimumEnergy == .zero)
        #expect(try await store.minimumTime == .zero)
        try await store.reset()
        await #expect(throws: StorageError.self) { try await store.minimumEnergy }
        await #expect(throws: StorageError.self) { try await store.minimumTime }
    }

    /// Verify counts reflect distinct stored nodes, edges, and initial nodes.
    @Test("Counts reflect distinct stored nodes, edges, and initial nodes.", arguments: StoreBackend.allCases)
    fileprivate func testCounts(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        #expect(try await store.nodeCount == 0)
        #expect(try await store.edgeCount == 0)
        #expect(try await store.initialNodeCount == 0)

        let source = try makeNode(1)
        let target = try makeNode(2)
        let sourceID = try await store.addNode(node: source)
        #expect(try await store.addNode(node: source) == sourceID)
        #expect(try await store.nodeCount == 1)

        let edge = makeEdge(target: target)
        let targetIDs =
            try await store.addEdges(
                node: sourceID,
                edges: [edge, edge, makeEdge(target: target, cost: 2)]
            )
            .map(\.id)
        #expect(try await store.nodeCount == 2)
        #expect(try await store.edgeCount == 2)
        _ = try await store.addEdges(node: sourceID, edges: [edge])
        _ = try await store.addEdges(node: targetIDs[0], edges: [edge])
        #expect(try await store.edgeCount == 3)

        try await store.makeInitial(node: sourceID)
        try await store.makeInitial(nodes: [sourceID, targetIDs[0], targetIDs[0]])
        #expect(try await store.initialNodeCount == 2)

        try await store.reset()
        #expect(try await store.nodeCount == 0)
        #expect(try await store.edgeCount == 0)
        #expect(try await store.initialNodeCount == 0)
    }

    /// Verify node interning and lookup operations.
    @Test("Equal nodes reuse their ID and can be looked up.", arguments: StoreBackend.allCases)
    fileprivate func testNodeIdentity(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let first = try makeNode(1)
        let equal = try makeNode(1)
        let missing = try makeNode(2)

        #expect(try await !store.exists(node: first))
        #expect(try await store.id(node: first) == nil)
        let id = try await store.addNode(node: first)
        #expect(try await store.addNode(node: equal) == id)
        #expect(try await store.exists(node: equal))
        #expect(try await store.id(node: equal) == id)
        #expect(try await store.ids(nodes: [missing, first, equal]) == [nil, id, id])
        #expect(try await store.node(id: id).node == first)
        #expect(try await store.nodes(ids: [id]).map(\.node) == [first])
        await #expect(throws: (any Error).self) { try await store.node(id: UUID()) }
    }

    /// Verify imported identifiers preserve linked-list order and failed inserts leave the store usable.
    @Test(
        "Stable imported IDs preserve node order and reject duplicate identities.",
        arguments: StoreBackend.allCases
    )
    fileprivate func testStableImportedIDs(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let first = try makeNode(1)
        let second = try makeNode(2)
        let firstID = UUID()
        let secondID = UUID()

        try await store.addNode(node: first, withID: firstID)
        #expect(try await store.id(node: first) == firstID)
        await #expect(throws: (any Error).self) { try await store.addNode(node: second, withID: firstID) }
        await #expect(throws: (any Error).self) { try await store.addNode(node: first, withID: secondID) }
        try await store.addNode(node: second, withID: secondID)

        let page = try await store.nodes(after: nil, limit: 1)
        #expect(page.items.map(\.node) == [first])
        let cursor = try #require(page.nextCursor)
        #expect(try await store.nodes(after: cursor, limit: 1).items.map(\.node) == [second])
        #expect(try await store.nodeCount == 2)
    }

    /// Verify empty graph batches are no-ops and duplicate batch nodes are rejected atomically.
    @Test(
        "Empty graph batches are no-ops and duplicate nodes are rejected.",
        arguments: StoreBackend.allCases
    )
    fileprivate func testAddNodesAndEdgesValidation(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let node = try makeNode(1)
        let id = try await store.addNode(node: node)

        #expect(try await store.addNodesAndEdges(nodes: [], edges: []).isEmpty)
        await #expect(throws: (any Error).self) {
            try await store.addNodesAndEdges(nodes: [node, node], edges: [[], []])
        }
        await #expect(throws: (any Error).self) {
            try await store.addNodesAndEdges(nodes: [node], edges: [])
        }
        #expect(try await store.nodes(after: nil, limit: 1).items.map(\.node) == [node])
        #expect(try await store.id(node: node) == id)
        #expect(try await store.edgeCount == 0)
    }

    /// Verify initial-node cursors reject nonempty positions for an empty list and out-of-range indices.
    @Test("In-memory initial-node cursors reject empty-list and out-of-range positions.")
    fileprivate func testInitialNodeCursorBounds() async throws {
        let store = InMemoryStore()
        let zero = 0
        let emptyCursor = StoreCursor(token: withUnsafeBytes(of: zero) { Data($0) })
        await #expect(throws: (any Error).self) {
            try await store.initialNodes(after: emptyCursor, limit: 1)
        }

        let node = try makeNode(1)
        let id = try await store.addNode(node: node)
        try await store.makeInitial(node: id)
        let outOfRange = 1
        let cursor = StoreCursor(token: withUnsafeBytes(of: outOfRange) { Data($0) })
        await #expect(throws: (any Error).self) {
            try await store.initialNodes(after: cursor, limit: 1)
        }
    }

    /// Verify bulk node insertion and retrieval preserve the requested order.
    @Test("Batch node operations preserve input order.", arguments: StoreBackend.allCases)
    fileprivate func testBatchNodes(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let first = try makeNode(1)
        let second = try makeNode(2)
        let missing = try makeNode(3)

        #expect(try await store.addNodes(nodes: []).isEmpty)
        let ids = try await store.addNodes(nodes: [first, second, first]).map(\.id)
        try #require(ids.count == 3)
        #expect(ids[0] == ids[2])
        #expect(ids[0] != ids[1])
        #expect(try await store.ids(nodes: [second, missing, first]) == [ids[1], nil, ids[0]])
        #expect(try await store.nodes(ids: [ids[1], ids[0], ids[1]]).map(\.node) == [second, first, second])
    }

    /// Verify single and bulk edge insertion and retrieval.
    @Test("Edge operations append distinct edges for each source.", arguments: StoreBackend.allCases)
    fileprivate func testEdgeOperations(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let first = try makeNode(1)
        let second = try makeNode(2)
        let target = try makeNode(3)
        let firstEdge = makeEdge(target: target)
        let secondEdge = makeEdge(target: second, cost: 2)
        let ids = try await store.addNodes(nodes: [first, second]).map(\.id)
        try #require(ids.count == 2)
        #expect(ids[0] != ids[1])
        #expect(try await store.id(node: first) == ids[0])

        let targetIDs = try await store.addEdges(node: ids[0], edges: [firstEdge, secondEdge]).map(\.id)
        let targetID = try #require(try await store.id(node: target))
        #expect(targetIDs == [targetID, ids[1]])
        let batchTargetIDs =
            try await store.addEdges(
                nodes: [ids[0], ids[1]],
                edges: [[secondEdge], [secondEdge, firstEdge]]
            )
            .map { $0.map(\.id) }
        #expect(batchTargetIDs == [[ids[1]], [ids[1], targetID]])
        let edgeLists = try await store.edges(nodes: [ids[0], ids[1]]).map(\.legacyEdges)
        try #require(edgeLists.count == 2)
        #expect(Set(edgeLists[0]) == Set([firstEdge, secondEdge]))
        #expect(edgeLists[0].count == 2)
        #expect(Set(edgeLists[1]) == Set([firstEdge, secondEdge]))
        #expect(edgeLists[1].count == 2)
        #expect(Set(try await store.edges(node: ids[0]).legacyEdges) == Set(edgeLists[0]))
    }

    /// Verify point and batch edge counts include distinct edges and preserve source order.
    @Test("Point and batch edge counts match each source.", arguments: StoreBackend.allCases)
    fileprivate func testEdgeCounts(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let first = try makeNode(1)
        let second = try makeNode(2)
        let isolated = try makeNode(3)
        let sharedTarget = try makeNode(4)
        let ids = try await store.addNodes(nodes: [first, second, isolated]).map(\.id)
        let repeatedEdge = makeEdge(target: sharedTarget)
        let firstEdges = [repeatedEdge, repeatedEdge, makeEdge(target: second, cost: 2)]
        let secondEdges = [makeEdge(target: sharedTarget, cost: 3)]

        _ = try await store.addEdges(nodes: [ids[0], ids[1]], edges: [firstEdges, secondEdges])

        #expect(try await store.edgeCount(node: ids[0]) == 2)
        #expect(try await store.edgeCount(node: ids[2]) == 0)
        #expect(try await store.edgeCount(nodes: [ids[1], ids[2], ids[0], ids[1]]) == [1, 0, 2, 1])
        #expect(try await store.edgeCount(nodes: []).isEmpty)
    }

    /// Verify single-source insertion registers targets and returns one ID per input edge.
    @Test("Edge insertion registers targets and preserves input ID order.", arguments: StoreBackend.allCases)
    fileprivate func testEdgeTargetIDs(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let source = try makeNode(0)
        let first = try makeNode(1)
        let second = try makeNode(2)
        let sourceID = try await store.addNode(node: source)
        let edges = [makeEdge(target: second), makeEdge(target: first), makeEdge(target: second)]

        #expect(try await !store.exists(node: first))
        #expect(try await !store.exists(node: second))
        let ids = try await store.addEdges(node: sourceID, edges: edges).map(\.id)
        let firstID = try #require(try await store.id(node: first))
        let secondID = try #require(try await store.id(node: second))
        #expect(ids == [secondID, firstID, secondID])
        #expect(try await store.nodes(ids: ids).map(\.node) == edges.map(\.target))
        #expect(try await store.addEdges(node: sourceID, edges: edges).map(\.id) == ids)
        #expect(try await store.addEdges(node: sourceID, edges: []).isEmpty)
        #expect(Set(try await store.edges(node: sourceID).legacyEdges) == Set(edges))
        #expect(try await store.edges(node: sourceID).edges.count == 2)
        let page = try await store.nodes(after: nil, limit: .max)
        #expect(page.nextCursor == nil)
        #expect(Set(page.items.map(\.node)) == Set([source, first, second]))
        #expect(page.items.count == 3)
    }

    /// Verify bulk insertion shares target IDs across lists and preserves empty lists.
    @Test("Batch edge insertion returns IDs grouped by source.", arguments: StoreBackend.allCases)
    fileprivate func testBatchEdgeTargetIDs(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let sources = try (0...2).map { try makeNode($0) }
        let sourceIDs = try await store.addNodes(nodes: sources).map(\.id)
        let first = try makeNode(3)
        let second = try makeNode(4)
        let edges = [
            [makeEdge(target: second), makeEdge(target: first), makeEdge(target: second)],
            [],
            [makeEdge(target: first), makeEdge(target: sources[0])],
        ]
        let ids = try await store.addEdges(nodes: sourceIDs, edges: edges).map { $0.map(\.id) }
        let firstID = try #require(try await store.id(node: first))
        let secondID = try #require(try await store.id(node: second))
        #expect(ids == [[secondID, firstID, secondID], [], [firstID, sourceIDs[0]]])
        #expect(try await store.addEdges(nodes: sourceIDs, edges: edges).map { $0.map(\.id) } == ids)
        #expect(try await store.addEdges(nodes: [], edges: []).isEmpty)
        let storedEdges = try await store.edges(nodes: sourceIDs).map(\.legacyEdges)
        #expect(storedEdges.map { Set($0) } == edges.map { Set($0) })
        #expect(storedEdges.map(\.count) == [2, 0, 2])
        let page = try await store.nodes(after: nil, limit: .max)
        #expect(page.items.count == 5)
        #expect(Set(page.items.map(\.node)) == Set(sources + [first, second]))
    }

    /// Verify invalid sources never cause target insertion or partial edge updates.
    @Test("Invalid edge sources leave targets and edges unchanged.", arguments: StoreBackend.allCases)
    fileprivate func testInvalidEdgeSources(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let source = try makeNode(0)
        let target = try makeNode(1)
        let sourceID = try await store.addNode(node: source)
        let edge = makeEdge(target: target)
        await #expect(throws: (any Error).self) {
            _ = try await store.addEdges(node: UUID(), edges: [edge])
        }
        await #expect(throws: (any Error).self) {
            _ = try await store.addEdges(nodes: [sourceID, UUID()], edges: [[edge], [edge]])
        }
        await #expect(throws: (any Error).self) {
            _ = try await store.addEdges(nodes: [sourceID, sourceID], edges: [[edge], [edge]])
        }
        #expect(try await !store.exists(node: target))
        #expect(try await store.edges(node: sourceID).edges.isEmpty)
        #expect(try await store.nodes(after: nil, limit: .max).items.map(\.node) == [source])
    }

    /// Verify initial marking is idempotent and all initial nodes can be paged.
    @Test("Initial nodes are marked once and can be paged.", arguments: StoreBackend.allCases)
    fileprivate func testInitialNodes(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let nodes = try (1...3).map { try makeNode($0) }
        let ids = try await store.addNodes(nodes: nodes).map(\.id)
        try #require(ids.count == nodes.count)
        #expect(try await !store.isInitial(node: ids[0]))
        try await store.makeInitial(node: ids[0])
        try await store.makeInitial(node: ids[0])
        try await store.makeInitial(nodes: [ids[1], ids[2], ids[1]])
        for id in ids {
            #expect(try await store.isInitial(node: id))
        }

        var result: [Node] = []
        var cursor: StoreCursor?
        for _ in 0..<4 {
            let page = try await store.initialNodes(after: cursor, limit: 1)
            #expect(page.items.count <= 1)
            result.append(contentsOf: page.items.map(\.node))
            cursor = page.nextCursor
            if cursor == nil {
                break
            }
        }
        #expect(cursor == nil)
        #expect(result.count == nodes.count)
        #expect(Set(result) == Set(nodes))
    }

    /// Verify initial-node pagination safely handles limits larger than the remainder.
    @Test("Initial-node pagination accepts a large limit.", arguments: StoreBackend.allCases)
    fileprivate func testInitialNodesLargeLimit(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let nodes = try (1...3).map { try makeNode($0) }
        let ids = try await store.addNodes(nodes: nodes).map(\.id)
        try await store.makeInitial(nodes: ids)
        let first = try await store.initialNodes(after: nil, limit: 1)
        let cursor = try #require(first.nextCursor)
        let rest = try await store.initialNodes(after: cursor, limit: .max)

        #expect(rest.nextCursor == nil)
        #expect(rest.items.count == 2)
        #expect(Set((first.items + rest.items).map(\.node)) == Set(nodes))
    }

    /// Verify node and edge pagination traverses the complete store.
    @Test("Node and edge pages visit every source once.", arguments: StoreBackend.allCases)
    fileprivate func testPagination(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let nodes = try (1...3).map { try makeNode($0) }
        let edges = nodes.map { [makeEdge(target: $0)] }
        let ids = try await store.addNodesAndEdges(nodes: nodes, edges: edges).map(\.id)

        var result: [Node] = []
        var cursor: StoreCursor?
        for _ in 0..<4 {
            let page = try await store.nodes(after: cursor, limit: 1)
            #expect(page.items.count <= 1)
            result.append(contentsOf: page.items.map(\.node))
            cursor = page.nextCursor
            if cursor == nil {
                break
            }
        }
        #expect(cursor == nil)
        #expect(result.count == nodes.count)
        #expect(Set(result) == Set(nodes))

        var views: [EdgePage] = []
        cursor = nil
        for _ in 0..<4 {
            let page = try await store.edges(after: cursor, limit: 1)
            #expect(page.items.count <= 1)
            views.append(contentsOf: page.items)
            cursor = page.nextCursor
            if cursor == nil {
                break
            }
        }
        #expect(cursor == nil)
        #expect(views.count == nodes.count)
        #expect(Set(views.map(\.node.id)) == Set(ids))
        for view in views {
            #expect(view.legacyEdges == [makeEdge(target: view.node.node)])
        }
    }

    /// Verify malformed inputs and limits are rejected.
    @Test("Invalid inputs are rejected.", arguments: StoreBackend.allCases)
    fileprivate func testInvalidInputs(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let node = try makeNode(1)
        let id = try await store.addNode(node: node)
        let unknown = UUID()

        await #expect(throws: (any Error).self) { try await store.addEdges(node: unknown, edges: []) }
        await #expect(throws: (any Error).self) { try await store.addEdges(nodes: [id], edges: []) }
        await #expect(throws: (any Error).self) { try await store.addNodesAndEdges(nodes: [node], edges: []) }
        await #expect(throws: (any Error).self) { try await store.makeInitial(node: unknown) }
        await #expect(throws: (any Error).self) { try await store.makeInitial(nodes: [id, unknown]) }
        await #expect(throws: (any Error).self) { try await store.nodes(ids: [unknown]) }
        try await store.makeInitial(node: id)
        let malformed = StoreCursor(token: Data())
        await #expect(throws: (any Error).self) { try await store.nodes(after: malformed, limit: 1) }
        await #expect(throws: (any Error).self) { try await store.initialNodes(after: malformed, limit: 1) }
        await #expect(throws: (any Error).self) { try await store.edges(after: malformed, limit: 1) }
        for limit in [0, -1] {
            await #expect(throws: (any Error).self) { try await store.nodes(after: nil, limit: limit) }
            await #expect(throws: (any Error).self) { try await store.initialNodes(after: nil, limit: limit) }
            await #expect(throws: (any Error).self) { try await store.edges(after: nil, limit: limit) }
        }
    }

    /// Verify edge pages limit source lists and never split one source's edges.
    @Test(
        "Edge pages return complete source edge lists within the source limit.",
        arguments: StoreBackend.allCases
    )
    fileprivate func testEdgePageLimit(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let source = try makeNode(0)
        let targets = try (1...3).map { try makeNode($0) }
        let expected = targets.map { makeEdge(target: $0) }
        let sourceID = try await store.addNode(node: source)
        let targetIDs = try await store.addEdges(node: sourceID, edges: expected).map(\.id)
        #expect(try await store.nodes(ids: targetIDs).map(\.node) == targets)
        let page = try await store.edges(after: nil, limit: 1)

        #expect(page.items.count == 1)
        #expect(page.items[0].node.node == source)
        #expect(Set(page.items[0].legacyEdges) == Set(expected))
        let cursor = try #require(page.nextCursor)
        let rest = try await store.edges(after: cursor, limit: .max)
        #expect(rest.nextCursor == nil)
        #expect(Set(rest.items.map(\.node.node)) == Set(targets))
        #expect(rest.items.allSatisfy { $0.edges.isEmpty })
    }

    /// Verify edge-view comparisons do not assume transition ordering.
    @Test("Edge views contain the same transitions regardless of order.", arguments: StoreBackend.allCases)
    fileprivate func testEdgeOrder(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let source = try makeNode(0)
        let targets = try (1...16).map { try makeNode($0) }
        let expected = targets.map { makeEdge(target: $0) }
        let sourceID = try await store.addNode(node: source)
        #expect(try await store.addEdges(node: sourceID, edges: expected).count == expected.count)
        let page = try await store.edges(after: nil, limit: .max)
        let actual = page.items.flatMap(\.legacyEdges)

        #expect(Set(actual) == Set(expected))
    }

    /// Verify loading merges data, preserves UUIDs, and deduplicates repeated nodes and edges.
    @Test("Load merges graph data and preserves identities.", arguments: StoreBackend.allCases)
    fileprivate func testLoadStructure(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let original = try makeNode(0)
        let source = try makeNode(1)
        let target = try makeNode(2)
        let originalID = try await store.addNode(node: original)
        let sourceID = try await store.addNode(node: source)
        try await store.makeInitial(node: originalID)
        let originalEdge = makeEdge(target: original)
        _ = try await store.addEdges(node: sourceID, edges: [originalEdge])
        let addedEdge = makeEdge(target: target)
        let selfEdge = makeEdge(target: target, cost: 2)
        let structure = KripkeStructure(
            nodes: [source, target, target],
            edges: [source: [addedEdge, addedEdge], target: [selfEdge]],
            initialStates: [source, target]
        )
        try await store.load(structure: structure)
        let targetID = try #require(try await store.id(node: target))
        try await store.load(structure: structure)
        #expect(try await store.ids(nodes: [original, source, target]) == [originalID, sourceID, targetID])
        let page = try await store.nodes(after: nil, limit: .max)
        #expect(page.items.count == 3)
        #expect(Set(page.items.map(\.node)) == Set([original, source, target]))
        #expect(Set(try await store.edges(node: sourceID).legacyEdges) == Set([originalEdge, addedEdge]))
        #expect(try await store.edges(node: sourceID).edges.count == 2)
        #expect(try await store.edges(node: targetID).legacyEdges == [selfEdge])
        let initials = try await store.initialNodes(after: nil, limit: .max)
        #expect(initials.items.count == 3)
        #expect(Set(initials.items.map(\.node)) == Set([original, source, target]))
    }

    /// Verify empty loads leave both empty and populated stores unchanged.
    @Test("Loading an empty graph does not reset the store.", arguments: StoreBackend.allCases)
    fileprivate func testLoadEmptyStructure(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let empty = KripkeStructure(nodes: [], edges: [:], initialStates: [])
        try await store.load(structure: empty)
        #expect(try await store.nodes(after: nil, limit: 1).items.isEmpty)
        let node = try makeNode(0)
        let id = try await store.addNode(node: node)
        let edge = makeEdge(target: node)
        _ = try await store.addEdges(node: id, edges: [edge])
        try await store.makeInitial(node: id)
        try await store.load(structure: empty)
        #expect(try await store.id(node: node) == id)
        #expect(try await store.nodes(after: nil, limit: .max).items.map(\.node) == [node])
        #expect(try await store.edges(node: id).legacyEdges == [edge])
        #expect(try await store.isInitial(node: id))
    }

    /// Verify malformed loads roll back new nodes, edges, and initial markers.
    @Test("Malformed graph loads are atomic and leave the store reusable.", arguments: StoreBackend.allCases)
    fileprivate func testLoadMalformedStructure(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let original = try makeNode(0)
        let added = try makeNode(1)
        let missing = try makeNode(2)
        let originalID = try await store.addNode(node: original)
        let originalEdge = makeEdge(target: original)
        _ = try await store.addEdges(node: originalID, edges: [originalEdge])
        try await store.makeInitial(node: originalID)
        let malformed = KripkeStructure(
            nodes: [added],
            edges: [original: [makeEdge(target: added)], missing: [originalEdge]],
            initialStates: [added]
        )
        await #expect(throws: (any Error).self) { try await store.load(structure: malformed) }
        #expect(try await store.ids(nodes: [original, added, missing]) == [originalID, nil, nil])
        #expect(try await store.nodes(after: nil, limit: .max).items.map(\.node) == [original])
        #expect(try await store.edges(node: originalID).legacyEdges == [originalEdge])
        #expect(try await store.initialNodes(after: nil, limit: .max).items.map(\.node) == [original])
        let valid = KripkeStructure(nodes: [added], edges: [added: []], initialStates: [added])
        try await store.load(structure: valid)
        #expect(
            Set(try await store.nodes(after: nil, limit: .max).items.map(\.node)) == Set([original, added])
        )
        #expect(
            Set(try await store.initialNodes(after: nil, limit: .max).items.map(\.node))
                == Set([original, added])
        )
    }

    /// Verify reset clears graph data and leaves the store reusable.
    @Test("Reset clears graph data and allows reuse.", arguments: StoreBackend.allCases)
    fileprivate func testReset(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let node = try makeNode(1)
        let id = try await store.addNode(node: node)
        #expect(try await store.addEdges(node: id, edges: [makeEdge(target: node)]).map(\.id) == [id])
        try await store.makeInitial(node: id)

        try await store.reset()
        #expect(try await !store.exists(node: node))
        #expect(try await store.nodes(after: nil, limit: 1).items.isEmpty)
        #expect(try await store.initialNodes(after: nil, limit: 1).items.isEmpty)
        #expect(try await store.edges(after: nil, limit: 1).items.isEmpty)
        let newId = try await store.addNode(node: node)
        #expect(try await store.edges(node: newId).edges.isEmpty)
        #expect(try await !store.isInitial(node: newId))
    }
}

// swiftlint:enable file_length
