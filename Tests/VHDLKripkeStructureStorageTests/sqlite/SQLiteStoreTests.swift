import Foundation
import Testing
import VHDLKripkeStructures
import VHDLParsing

@testable import VHDLKripkeStructureStorage

/// Persistence, identity, and failure tests specific to the SQLite backend.
@Suite
struct SQLiteStoreTests {  // swiftlint:disable:this type_body_length
    /// Create a uniquely named directory removed by each disk-backed test.
    private func directory() throws -> URL {
        let result = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: true)
        return result
    }

    /// Create a graph node with an integer property.
    private func node(_ value: Int) throws -> Node {
        Node(
            type: .read,
            currentState: try #require(VariableName(rawValue: "State")),
            executeOnEntry: true,
            nextState: try #require(VariableName(rawValue: "State")),
            properties: [try #require(VariableName(rawValue: "Value")): .integer(value: value)]
        )
    }

    /// Create an edge with a distinguishable cost.
    private func edge(_ target: Node, cost: UInt = 1) -> Edge {
        Edge(
            target: target,
            cost: Cost(
                time: ScientificQuantity(coefficient: cost, exponent: 0),
                energy: ScientificQuantity(coefficient: .max, exponent: -3)
            )
        )
    }

    /// Persist UUIDs, initial markers, target registration, and distinct edge costs.
    @Test("SQLite graphs survive reopening, and fresh opening clears them.")
    func persistence() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("graph.sqlite")
        let store = try SQLiteStore(fileURL: file)
        let source = try self.node(0)
        let target = try self.node(1)
        let sourceID = UUID()
        try await store.addNode(node: source, withID: sourceID)
        let edges = [self.edge(target), self.edge(target, cost: 2), self.edge(target)]
        let targets = try await store.addEdges(node: sourceID, edges: edges).map(\.id)
        try await store.makeInitial(node: sourceID)
        let sizes = try #require(try await store.fileSizes())
        #expect(sizes.database > 0)
        #expect(sizes.wal > 0)
        await store.close()

        let reopened = try SQLiteStore(fileURL: file, reset: false)
        #expect(try await reopened.nodeCount == 2)
        #expect(try await reopened.edgeCount == 2)
        #expect(try await reopened.initialNodeCount == 1)
        #expect(try await reopened.id(node: source) == sourceID)
        #expect(try await reopened.ids(nodes: edges.map(\.target)) == targets.map { Optional($0) })
        #expect(try await reopened.minimumTime == edges[0].cost.time)
        #expect(try await reopened.minimumEnergy == edges[0].cost.energy)
        #expect(try await reopened.isInitial(node: sourceID))
        #expect(Set(try await reopened.edges(node: sourceID).legacyEdges) == Set(edges))
        #expect(try await reopened.edges(node: sourceID).edges.count == 2)
        await reopened.close()

        let fresh = try SQLiteStore(fileURL: file)
        #expect(try await fresh.nodeCount == 0)
        #expect(try await fresh.edgeCount == 0)
        #expect(try await fresh.initialNodeCount == 0)
        #expect(try await fresh.nodes(after: nil, limit: 1).items.isEmpty)
        #expect(try await fresh.edges(after: nil, limit: 1).items.isEmpty)
        await fresh.close()
    }

    /// Confirm equality ignores variable-name casing, property order, and the sign of decimal zero.
    @Test("SQLite identity matches Node equality rather than encoded JSON bytes.")
    func identity() async throws {
        let store = try SQLiteStore()
        let state = try #require(VariableName(rawValue: "State"))
        let lowerState = try #require(VariableName(rawValue: "state"))
        let firstName = try #require(VariableName(rawValue: "First"))
        let secondName = try #require(VariableName(rawValue: "Second"))
        let vectorName = try #require(VariableName(rawValue: "VectorValue"))
        let vector = try #require(VectorLiteral(rawValue: "\"01\""))
        var firstProperties: [VariableName: SignalLiteral] = [:]
        firstProperties[firstName] = .decimal(value: -0.0)
        firstProperties[secondName] = .integer(value: 42)
        firstProperties[vectorName] = .vector(value: vector)
        var secondProperties: [VariableName: SignalLiteral] = [:]
        secondProperties[try #require(VariableName(rawValue: "vectorvalue"))] = .vector(value: vector)
        secondProperties[try #require(VariableName(rawValue: "second"))] = .integer(value: 42)
        secondProperties[try #require(VariableName(rawValue: "first"))] = .decimal(value: 0.0)
        let first = Node(
            type: .read,
            currentState: state,
            executeOnEntry: true,
            nextState: state,
            properties: firstProperties
        )
        let equal = Node(
            type: .read,
            currentState: lowerState,
            executeOnEntry: true,
            nextState: lowerState,
            properties: secondProperties
        )
        #expect(first == equal)
        let id = try await store.addNode(node: first)
        #expect(try await store.addNode(node: equal) == id)
        #expect(try await store.nodes(after: nil, limit: .max).items.count == 1)
        #expect(try await store.nodes(ids: [id])[0].node.currentState.rawValue == "State")
        await store.close()
    }

    /// Confirm conservative indexed-vector keys cannot merge unequal node values.
    @Test("Indexed-vector key collisions preserve exact node identity.")
    func indexedVectors() async throws {
        let store = try SQLiteStore()
        let state = try #require(VariableName(rawValue: "State"))
        let name = try #require(VariableName(rawValue: "Value"))
        let nodes = [BitLiteral.low, .high]
            .map { value in
                Node(
                    type: .read,
                    currentState: state,
                    executeOnEntry: true,
                    nextState: state,
                    properties: [
                        name: .vector(
                            value: .indexed(
                                values: IndexedVector(values: [
                                    IndexedValue(index: .others, value: .bit(value: value))
                                ])
                            )
                        )
                    ]
                )
            }
        let ids = try await store.addNodes(nodes: nodes).map(\.id)
        #expect(ids[0] != ids[1])
        #expect(try await store.addNodes(nodes: Array(nodes.reversed())).map(\.id) == Array(ids.reversed()))
        #expect(try await store.nodes(ids: ids).map(\.node) == nodes)
        await store.close()
    }

    /// Concurrent callers serialize node interning and retain every distinct edge.
    @Test("Concurrent edge insertion interns a shared target once.")
    func concurrentInsertion() async throws {
        let store = try SQLiteStore()
        let sourceID = try await store.addNode(node: self.node(0))
        let target = try self.node(1)
        let ids = try await withThrowingTaskGroup(of: UUID.self, returning: [UUID].self) { group in
            for cost in 1...20 {
                group.addTask {
                    let ids = try await store.addEdges(
                        node: sourceID,
                        edges: [self.edge(target, cost: UInt(cost))]
                    )
                    return try #require(ids.first).id
                }
            }
            var result: [UUID] = []
            for try await id in group { result.append(id) }
            return result
        }
        #expect(Set(ids).count == 1)
        #expect(try await store.nodes(after: nil, limit: .max).items.count == 2)
        #expect(try await store.edges(node: sourceID).edges.count == 20)
        await store.close()
    }

    /// Reject ID and value collisions without changing stored graph data.
    @Test("Caller-supplied UUIDs reject duplicate IDs and equal node values.")
    func stableIDs() async throws {
        let store = try SQLiteStore()
        let first = try self.node(1)
        let second = try self.node(2)
        let id = UUID()
        try await store.addNode(node: first, withID: id)
        await #expect(throws: (any Error).self) { try await store.addNode(node: second, withID: id) }
        await #expect(throws: (any Error).self) { try await store.addNode(node: first, withID: UUID()) }
        #expect(try await store.nodes(ids: [id]).map(\.node) == [first])
        #expect(try await !store.exists(node: second))
        await store.close()
    }

    /// Check indexed insertion merges equal values, preserves costs, and rolls back on missing endpoints.
    @Test("SQLite indexed batches preserve graph identity and roll back invalid references.")
    func indexedBatches() async throws {
        let store = try SQLiteStore()
        let source = try self.node(0)
        let target = try self.node(1)
        let sourceID = try await store.addNode(node: source)
        try await store.makeInitial(node: sourceID)
        let firstEdge = self.edge(target)
        let secondEdge = self.edge(target, cost: 2)
        let encoder = SQLiteStore.makeEncoder()
        let result = try await store.addIndexedBatch(
            nodes: try [source, target, target].map { try SQLitePreparedNode(node: $0, encoder: encoder) },
            adjacency: [
                SQLiteBatchAdjacency(
                    source: .incoming(0),
                    targets: [.incoming(1), .incoming(2)],
                    cost: firstEdge.cost
                )
            ],
            profile: true
        )
        let ids = result.ids
        let profile = try #require(result.profile)
        #expect(profile.transactionSeconds >= profile.nodeSeconds + profile.edgeSeconds)
        #expect(profile.beginSeconds >= 0)
        #expect(profile.commitSeconds >= 0)
        #expect(
            profile.transactionSeconds
                >= profile.beginSeconds + profile.nodeSeconds + profile.edgeSeconds + profile.commitSeconds
        )
        let targetID = try #require(ids.last)
        #expect(ids == [sourceID, targetID, targetID])
        let unprofiled = try await store.addIndexedBatch(
            nodes: [],
            adjacency: [
                SQLiteBatchAdjacency(
                    source: .stored(sourceID),
                    targets: [.stored(targetID)],
                    cost: secondEdge.cost
                )
            ]
        )
        #expect(unprofiled.profile.map { _ in true } == nil)
        let missing = try self.node(2)
        let preparedMissing = try SQLitePreparedNode(node: missing, encoder: encoder)
        await #expect(throws: SQLiteStoreError.self) {
            _ = try await store.addIndexedBatch(
                nodes: [preparedMissing],
                adjacency: [
                    SQLiteBatchAdjacency(
                        source: .stored(sourceID),
                        targets: [.incoming(0), .stored(UUID())],
                        cost: firstEdge.cost
                    )
                ],
                profile: true
            )
        }
        let edges = try await store.edges(node: sourceID).legacyEdges
        #expect(edges.count == 2)
        #expect(Set(edges) == [firstEdge, secondEdge])
        #expect(try await store.id(node: missing) == nil)
        #expect(try await store.isInitial(node: sourceID))
        await store.close()
    }

    /// Transaction timing is emitted only after commit, and failures still roll back.
    @Test("SQLite transaction profiling preserves rollback behavior.")
    func transactionProfilingRollback() throws {
        let database = try SQLiteConnection(path: ":memory:")
        try database.execute("CREATE TABLE sample(value INTEGER)")
        var completed = 0
        try database.transaction(profile: { _, _ in completed += 1 }) {
            try database.execute("INSERT INTO sample VALUES (1)")
        }
        #expect(throws: StorageError.self) {
            try database.transaction(profile: { _, _ in completed += 1 }) {
                try database.execute("INSERT INTO sample VALUES (2)")
                throw StorageError.invalidInput(message: "Test rollback.")
            }
        }
        #expect(completed == 1)
        #expect(try database.statement("SELECT 1 FROM sample WHERE value = 1") { try database.next($0) })
        #expect(try !database.statement("SELECT 1 FROM sample WHERE value = 2") { try database.next($0) })
    }

    /// Checkpoint thresholds are connection-local and invalid values do not change them.
    @Test("SQLite checkpoint experiments preserve the setting on invalid input.")
    func checkpointSettings() async throws {
        let store = try SQLiteStore()
        let initial = try await store.walCheckpointSettings()
        #expect(initial.pageSize > 0)
        try await store.setWALAutoCheckpoint(pages: 8192)
        let configured = try await store.walCheckpointSettings()
        #expect(configured.pages == 8192)
        #expect(configured.pageSize == initial.pageSize)
        await #expect(throws: StorageError.self) { try await store.setWALAutoCheckpoint(pages: 0) }
        await #expect(throws: StorageError.self) { try await store.setWALAutoCheckpoint(pages: -1) }
        #expect(try await store.walCheckpointSettings().pages == 8192)
        await store.close()
    }

    /// Force a mid-batch SQLite failure to verify source, target, and edge rollback.
    @Test("SQLite errors roll back all mutations in a batch.")
    func rollback() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("rollback.sqlite")
        let store = try SQLiteStore(fileURL: file)
        let original = try self.node(0)
        let originalID = try await store.addNode(node: original)
        try await store.makeInitial(node: originalID)
        let connection = try SQLiteConnection(path: file.path)
        try connection.execute(
            "CREATE TRIGGER fail_second_edge BEFORE INSERT ON edges "
                + "WHEN (SELECT COUNT(*) FROM edges) >= 1 BEGIN SELECT RAISE(ABORT, 'test failure'); END"
        )
        let sources = try [self.node(1), self.node(2)]
        let targets = try [self.node(3), self.node(4)]
        await #expect(throws: SQLiteStoreError.self) {
            _ = try await store.addNodesAndEdges(
                nodes: sources,
                edges: [[self.edge(targets[0])], [self.edge(targets[1])]]
            )
        }
        #expect(try await store.nodes(after: nil, limit: .max).items.map(\.node) == [original])
        #expect(try await store.edges(node: originalID).edges.isEmpty)
        #expect(try await store.isInitial(node: originalID))
        let structure = KripkeStructure(
            nodes: sources + targets,
            edges: [sources[0]: [self.edge(targets[0])], sources[1]: [self.edge(targets[1])]],
            initialStates: Set(sources)
        )
        await #expect(throws: SQLiteStoreError.self) {
            try await store.load(structure: structure)
        }
        #expect(try await store.nodes(after: nil, limit: .max).items.map(\.node) == [original])
        #expect(try await store.edges(node: originalID).edges.isEmpty)
        #expect(try await store.initialNodes(after: nil, limit: .max).items.map(\.node) == [original])
        await #expect(throws: SQLiteStoreError.self) {
            _ = try await store.addEdges(node: originalID, edges: targets.map { self.edge($0) })
        }
        #expect(try await store.ids(nodes: targets) == [nil, nil])
        #expect(try await store.edges(node: originalID).edges.isEmpty)
        try connection.execute("DROP TRIGGER fail_second_edge")
        #expect(try await store.addEdges(node: originalID, edges: [self.edge(targets[0])]).count == 1)
        await store.close()
    }

    /// Check cross-backend JSON Lines import/export preserves UUIDs and complete source lists.
    @Test("SQLite interoperates with incremental JSON Lines storage.")
    func jsonLines() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("graph.jsonl")
        let source = try self.node(0)
        let targets = try (1...1025).map { try self.node($0) }
        let store = try SQLiteStore(fileURL: directory.appendingPathComponent("graph.sqlite"))
        let sourceID = try await store.addNode(node: source)
        let targetIDs = try await store.addEdges(node: sourceID, edges: targets.map { self.edge($0) })
            .map(\.id)
        try await store.makeInitial(node: sourceID)
        try await store.writeJSONLines(to: file, pageSize: 1)
        let memory = try await InMemoryStore(contentsOfJSONLines: file)
        #expect(try await memory.edges(node: sourceID).edges.count == targets.count)
        #expect(try await memory.ids(nodes: targets) == targetIDs.map { Optional($0) })
        let imported = try SQLiteStore()
        try await KripkeStructureStoreJSONLinesImporter.load(
            from: file,
            into: imported,
            decoder: JSONDecoder()
        )
        #expect(try await imported.id(node: source) == sourceID)
        #expect(try await imported.ids(nodes: targets) == targetIDs.map { Optional($0) })
        #expect(try await imported.isInitial(node: sourceID))
        #expect(
            Set(try await imported.edges(node: sourceID).legacyEdges) == Set(targets.map { self.edge($0) })
        )
        await imported.close()
        await store.close()
    }

    /// Verify protocol-typed export uses stored IDs and continues across edges with the same endpoints.
    @Test("SQLite JSON Lines export pages parallel edges without looking up node values.")
    func jsonLinesDirectIDs() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("parallel.sqlite")
        let fileURL = directory.appendingPathComponent("parallel.jsonl")
        let sqlite = try SQLiteStore(fileURL: databaseURL)
        let store: any KripkeStructureStore = sqlite
        let source = try self.node(0)
        let target = try self.node(1)
        let edges = [self.edge(target), self.edge(target, cost: 2), self.edge(source, cost: 3)]
        let ids = try await store.addNodesAndEdges(nodes: [source, target], edges: [edges, []]).map(\.id)
        let sourceID = try #require(ids.first)
        try await store.makeInitial(nodes: ids)
        do {
            let connection = try SQLiteConnection(path: databaseURL.path)
            try connection.execute("UPDATE nodes SET identity = 0")
        }
        #expect(try await store.id(node: source) == nil)
        try await store.writeJSONLines(to: fileURL, pageSize: 1)
        let restored = try await InMemoryStore(contentsOfJSONLines: fileURL)
        #expect(try await restored.ids(nodes: [source, target]) == ids.map { Optional($0) })
        #expect(Set(try await restored.edges(node: sourceID).legacyEdges) == Set(edges))
        #expect(
            Set(try await restored.initialNodes(after: nil, limit: 2).items.map(\.node))
                == Set([source, target])
        )
        await sqlite.close()
    }

    /// Validate paths, database ownership, incompatible versions, and closed-store errors.
    @Test("SQLite rejects invalid files and operations after closure.")
    func invalidDatabases() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let remoteURL = try #require(URL(string: "https://example.com"))
        #expect(throws: (any Error).self) { try SQLiteStore(fileURL: remoteURL) }
        #expect(throws: (any Error).self) { try SQLiteStore(fileURL: directory) }
        let foreignFile = directory.appendingPathComponent("foreign.sqlite")
        let foreign = try SQLiteConnection(path: foreignFile.path)
        try foreign.execute("CREATE TABLE unrelated(value TEXT)")
        #expect(throws: (any Error).self) { try SQLiteStore(fileURL: foreignFile) }
        let file = directory.appendingPathComponent("future.sqlite")
        let store = try SQLiteStore(fileURL: file)
        let node = try self.node(1)
        let id = try await store.addNode(node: node)
        let connection = try SQLiteConnection(path: file.path)
        try connection.execute("PRAGMA user_version = 3")
        #expect(throws: (any Error).self) { try SQLiteStore(fileURL: file) }
        #expect(try await store.nodes(ids: [id]).map(\.node) == [node])
        await store.close()
        await store.close()
        await #expect(throws: (any Error).self) { try await store.nodes(after: nil, limit: 1) }
        await #expect(throws: (any Error).self) { try await store.addNode(node: node) }
        await #expect(throws: (any Error).self) { try await store.nodeCount }
        await #expect(throws: (any Error).self) { try await store.edgeCount }
        await #expect(throws: (any Error).self) { try await store.initialNodeCount }
    }

    /// Refuse damaged schemas before clearing any surviving graph data.
    @Test("SQLite opening rejects missing graph tables without resetting nodes.")
    func damagedSchema() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("damaged.sqlite")
        let store = try SQLiteStore(fileURL: file)
        let node = try self.node(0)
        let id = try await store.addNode(node: node)
        await store.close()
        let connection = try SQLiteConnection(path: file.path)
        try connection.execute("DROP TABLE edges")
        #expect(throws: (any Error).self) { try SQLiteStore(fileURL: file) }
        let preserved = try connection.statement("SELECT id FROM nodes") {
            try #require(try connection.next($0))
            return try connection.uuid($0, column: 0)
        }
        #expect(preserved == id)
    }

    /// Rebuild legacy databases only when the caller allows their graph to be discarded.
    @Test("Version 1 databases are rebuilt on reset and rejected otherwise.")
    func versionOneUpgrade() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("legacy.sqlite")
        do {
            let connection = try SQLiteConnection(path: file.path)
            try connection.execute(
                "CREATE TABLE nodes(sequence INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, "
                    + "identity BLOB NOT NULL, payload BLOB NOT NULL, initial INTEGER NOT NULL DEFAULT 0)"
            )
            try connection.execute(
                "CREATE TABLE edges(source TEXT NOT NULL, target TEXT NOT NULL, cost BLOB NOT NULL, "
                    + "PRIMARY KEY(source, target, cost)) WITHOUT ROWID"
            )
            try connection.execute("PRAGMA application_id = 1263752241")
            try connection.execute("PRAGMA user_version = 1")
        }
        #expect(throws: (any Error).self) { try SQLiteStore(fileURL: file, reset: false) }
        let store = try SQLiteStore(fileURL: file)
        let node = try self.node(0)
        let id = try await store.addNode(node: node)
        await store.close()
        let reopened = try SQLiteStore(fileURL: file, reset: false)
        #expect(try await reopened.id(node: node) == id)
        await reopened.close()
    }

    /// Distinct nodes sharing an identity hash remain separate and are found by value.
    @Test("Identity hash collisions are resolved by node equality.")
    func hashCollisions() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("collisions.sqlite")
        let store = try SQLiteStore(fileURL: file)
        let first = try self.node(1)
        let second = try self.node(2)
        let secondID = try await store.addNode(node: second)
        let firstID = try await store.addNode(node: first)
        let hash = try await store.hash(first)
        let connection = try SQLiteConnection(path: file.path)
        try connection.execute("UPDATE nodes SET identity = ?", [.integer(hash)])
        #expect(firstID != secondID)
        #expect(try await store.id(node: first) == firstID)
        #expect(try await store.addNode(node: first) == firstID)
        #expect(try await store.nodeCount == 2)
        await store.close()
    }

    /// Generated IDs increase in both byte and string order, carrying across the counter's halves.
    @Test("Generated node IDs increase monotonically.")
    func sequentialIDs() async throws {
        var generator = SequentialUUIDGenerator(timestamp: 1, counter: (UInt64(1) << 52) - 3)
        let ids = (0..<6).map { _ in generator.next() }
        #expect(ids.map(\.uuidString) == ids.map(\.uuidString).sorted())
        #expect(Set(ids).count == ids.count)
        #expect(ids.allSatisfy { $0.uuidString.dropFirst(14).first == "7" })
        let store = try SQLiteStore()
        let stored = try await store.addNodes(nodes: try (0..<20).map { try self.node($0) })
        #expect(stored.map(\.id.uuidString) == stored.map(\.id.uuidString).sorted())
        await store.close()
    }

    /// Custom key strategies bypass raw payload copying and still round-trip.
    @Test("SQLite export re-encodes records for custom key strategies.")
    func customKeyExport() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("snake.jsonl")
        let store = try SQLiteStore()
        let source = try self.node(0)
        let target = try self.node(1)
        let ids = try await store.addNodesAndEdges(nodes: [source], edges: [[self.edge(target)]]).map(\.id)
        try await store.makeInitial(nodes: ids)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        try await store.writeJSONLines(to: file, encoder: encoder)
        let content = try String(contentsOf: file, encoding: .utf8)
        #expect(content.contains("\"node_id\""))
        #expect(content.contains("\"source_id\""))
        #expect(content.contains("\"current_state\""))
        #expect(!content.contains("\"currentState\""))
        await store.close()
    }

    /// Reject malformed and stale cursors without integer overflow at large limits.
    @Test("SQLite pagination rejects stale cursors after reset.")
    func cursors() async throws {
        let store = try SQLiteStore()
        _ = try await store.addNodes(nodes: [self.node(1), self.node(2)])
        let first = try await store.nodes(after: nil, limit: 1)
        let cursor = try #require(first.nextCursor)
        #expect(try await store.nodes(after: cursor, limit: .max).items.count == 1)
        try await store.reset()
        _ = try await store.addNodes(nodes: [self.node(3), self.node(4)])
        await #expect(throws: (any Error).self) { try await store.nodes(after: cursor, limit: 1) }
        await store.close()
    }
}
