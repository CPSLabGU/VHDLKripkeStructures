import Foundation
import Testing
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLParsing

/// Backends that should run the shared store contract tests.
private enum StoreBackend: String, CaseIterable, Sendable {
    /// The in-memory implementation of the storage contract.
    case inMemory

    /// Create a fresh instance of this backend.
    func makeStore() async throws -> any KripkeStructureStore {
        switch self {
        case .inMemory:
            return InMemoryStore()
        }
    }
}

/// Tests for the public storage contract, shared by every backend.
@Suite
struct KripkeStructureStoreTests {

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
        #expect(try await store.nodes(ids: [id]) == [first])
    }

    /// Verify bulk node insertion and retrieval preserve the requested order.
    @Test("Batch node operations preserve input order.", arguments: StoreBackend.allCases)
    fileprivate func testBatchNodes(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let first = try makeNode(1)
        let second = try makeNode(2)
        let missing = try makeNode(3)

        #expect(try await store.addNodes(nodes: []).isEmpty)
        let ids = try await store.addNodes(nodes: [first, second, first])
        try #require(ids.count == 3)
        #expect(ids[0] == ids[2])
        #expect(ids[0] != ids[1])
        #expect(try await store.ids(nodes: [second, missing, first]) == [ids[1], nil, ids[0]])
        #expect(try await store.nodes(ids: [ids[1], ids[0], ids[1]]) == [second, first, second])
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
        let ids = try await store.addNodesAndEdges(
            nodes: [first, second],
            edges: [[firstEdge], [secondEdge]]
        )
        try #require(ids.count == 2)
        #expect(ids[0] != ids[1])
        #expect(try await store.id(node: first) == ids[0])

        try await store.addEdges(node: ids[0], edges: [firstEdge, secondEdge])
        try await store.addEdges(nodes: [ids[0], ids[1]], edges: [[secondEdge], [firstEdge]])
        let edgeLists = try await store.edges(nodes: [ids[0], ids[1]])
        try #require(edgeLists.count == 2)
        #expect(Set(edgeLists[0]) == Set([firstEdge, secondEdge]))
        #expect(edgeLists[0].count == 2)
        #expect(Set(edgeLists[1]) == Set([firstEdge, secondEdge]))
        #expect(edgeLists[1].count == 2)
        #expect(Set(try await store.edges(node: ids[0])) == Set(edgeLists[0]))
    }

    /// Verify initial marking is idempotent and all initial nodes can be paged.
    @Test("Initial nodes are marked once and can be paged.", arguments: StoreBackend.allCases)
    fileprivate func testInitialNodes(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let nodes = try (1...3).map { try makeNode($0) }
        let ids = try await store.addNodes(nodes: nodes)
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
            result.append(contentsOf: page.items)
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
        let ids = try await store.addNodes(nodes: nodes)
        try await store.makeInitial(nodes: ids)
        let first = try await store.initialNodes(after: nil, limit: 1)
        let cursor = try #require(first.nextCursor)
        let rest = try await store.initialNodes(after: cursor, limit: .max)

        #expect(rest.nextCursor == nil)
        #expect(rest.items.count == 2)
        #expect(Set(first.items + rest.items) == Set(nodes))
    }

    /// Verify node and edge pagination traverses the complete store.
    @Test("Node and edge pages visit every source once.", arguments: StoreBackend.allCases)
    fileprivate func testPagination(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let nodes = try (1...3).map { try makeNode($0) }
        let edges = nodes.map { [makeEdge(target: $0)] }
        let ids = try await store.addNodesAndEdges(nodes: nodes, edges: edges)

        var result: [Node] = []
        var cursor: StoreCursor?
        for _ in 0..<4 {
            let page = try await store.nodes(after: cursor, limit: 1)
            #expect(page.items.count <= 1)
            result.append(contentsOf: page.items)
            cursor = page.nextCursor
            if cursor == nil {
                break
            }
        }
        #expect(cursor == nil)
        #expect(result.count == nodes.count)
        #expect(Set(result) == Set(nodes))

        var views: [EdgeView] = []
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
        #expect(Set(views.map(\.nodeId)) == Set(ids))
        for view in views {
            #expect(view.edges == [makeEdge(target: view.node)])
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

    /// Verify cursors are specific to their query type.
    @Test("Cursors cannot be used with another query.", arguments: StoreBackend.allCases)
    fileprivate func testCursorQueryIsolation(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let nodes = try (1...2).map { try makeNode($0) }
        _ = try await store.addNodes(nodes: nodes)
        let page = try await store.nodes(after: nil, limit: 1)
        let cursor = try #require(page.nextCursor)

        if backend == .inMemory {
            await withKnownIssue("InMemoryStore accepts node cursors in the edge query.") {
                await #expect(throws: (any Error).self) {
                    try await store.edges(after: cursor, limit: 1)
                }
            }
        } else {
            await #expect(throws: (any Error).self) { try await store.edges(after: cursor, limit: 1) }
        }
    }

    /// Verify initial-node cursors are scoped to their issuing store.
    @Test("Initial-node cursors cannot be used with another store.", arguments: StoreBackend.allCases)
    fileprivate func testCursorStoreIsolation(backend: StoreBackend) async throws {
        let first = try await backend.makeStore()
        let second = try await backend.makeStore()
        let nodes = try (1...2).map { try makeNode($0) }
        let firstIds = try await first.addNodes(nodes: nodes)
        let secondIds = try await second.addNodes(nodes: nodes)
        try await first.makeInitial(nodes: firstIds)
        try await second.makeInitial(nodes: secondIds)
        let cursor = try #require(try await first.initialNodes(after: nil, limit: 1).nextCursor)

        if backend == .inMemory {
            await withKnownIssue("InMemoryStore accepts initial-node cursors from another store.") {
                await #expect(throws: (any Error).self) {
                    try await second.initialNodes(after: cursor, limit: 1)
                }
            }
        } else {
            await #expect(throws: (any Error).self) {
                try await second.initialNodes(after: cursor, limit: 1)
            }
        }
    }

    /// Verify reset invalidates existing pagination cursors.
    @Test("Reset invalidates initial-node cursors.", arguments: StoreBackend.allCases)
    fileprivate func testResetInvalidatesCursors(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let nodes = try (1...2).map { try makeNode($0) }
        let ids = try await store.addNodes(nodes: nodes)
        try await store.makeInitial(nodes: ids)
        let cursor = try #require(try await store.initialNodes(after: nil, limit: 1).nextCursor)
        try await store.reset()
        let newIds = try await store.addNodes(nodes: nodes)
        try await store.makeInitial(nodes: newIds)

        if backend == .inMemory {
            await withKnownIssue("InMemoryStore accepts initial-node cursors after reset.") {
                await #expect(throws: (any Error).self) {
                    try await store.initialNodes(after: cursor, limit: 1)
                }
            }
        } else {
            await #expect(throws: (any Error).self) {
                try await store.initialNodes(after: cursor, limit: 1)
            }
        }
    }

    /// Verify an edge page does not exceed its requested limit.
    @Test("Edge pages respect the edge limit.", arguments: StoreBackend.allCases)
    fileprivate func testEdgePageLimit(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let source = try makeNode(0)
        let targets = try (1...3).map { try makeNode($0) }
        let expected = targets.map { makeEdge(target: $0) }
        _ = try await store.addNodesAndEdges(nodes: [source], edges: [expected])
        var result: [Edge] = []
        var cursor: StoreCursor?
        for _ in 0...targets.count {
            let page = try await store.edges(after: cursor, limit: 1)
            let edgeCount = page.items.reduce(0) { $0 + $1.edges.count }
            if backend == .inMemory {
                withKnownIssue("InMemoryStore limits source nodes rather than edges.") {
                    #expect(edgeCount <= 1)
                }
            } else {
                #expect(edgeCount <= 1)
            }
            result.append(contentsOf: page.items.flatMap(\.edges))
            cursor = page.nextCursor
            if cursor == nil {
                break
            }
        }
        #expect(cursor == nil)
        #expect(result.count == expected.count)
        #expect(Set(result) == Set(expected))
    }

    /// Verify paged edge views preserve transition order.
    @Test("Edge views retain transition order.", arguments: StoreBackend.allCases)
    fileprivate func testEdgeOrder(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let source = try makeNode(0)
        let targets = try (1...16).map { try makeNode($0) }
        let expected = targets.map { makeEdge(target: $0) }
        _ = try await store.addNodesAndEdges(nodes: [source], edges: [expected])
        let page = try await store.edges(after: nil, limit: expected.count)
        let actual = page.items.flatMap(\.edges)

        if backend == .inMemory {
            withKnownIssue("InMemoryStore does not preserve edge order.", isIntermittent: true) {
                #expect(actual == expected)
            }
        } else {
            #expect(actual == expected)
        }
    }

    /// Verify reset clears graph data and leaves the store reusable.
    @Test("Reset clears graph data and allows reuse.", arguments: StoreBackend.allCases)
    fileprivate func testReset(backend: StoreBackend) async throws {
        let store = try await backend.makeStore()
        let node = try makeNode(1)
        let id = try await store.addNode(node: node)
        try await store.addEdges(node: id, edges: [makeEdge(target: node)])
        try await store.makeInitial(node: id)

        try await store.reset()
        #expect(try await !store.exists(node: node))
        #expect(try await store.nodes(after: nil, limit: 1).items.isEmpty)
        #expect(try await store.initialNodes(after: nil, limit: 1).items.isEmpty)
        #expect(try await store.edges(after: nil, limit: 1).items.isEmpty)
        let newId = try await store.addNode(node: node)
        #expect(try await store.edges(node: newId).isEmpty)
        #expect(try await !store.isInitial(node: newId))
    }
}
