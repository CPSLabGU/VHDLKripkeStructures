import Foundation
import Testing
import VHDLKripkeStructures
import VHDLParsing

@testable import VHDLKripkeStructureStorage

/// SQLite streamed import tests.
@Suite
struct SQLiteStoreJSONLinesTests {
    /// Coding key for custom JSON decoding.
    private struct JSONKey: CodingKey {
        /// The key's string representation.
        let stringValue: String
        /// The key's optional integer representation.
        let intValue: Int? = nil

        /// Create a string key.
        init(_ value: String) { self.stringValue = value }
        /// Create a coding key from a string.
        init?(stringValue: String) { self.stringValue = stringValue }
        /// Integer keys are not used.
        init?(intValue: Int) { nil }
    }

    /// Create a temporary directory.
    private func directory() throws -> URL {
        let result = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: true)
        return result
    }

    /// Create a distinct graph node.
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

    /// Encode a single stream record.
    private func line<Value: Encodable>(_ value: Value) throws -> String {
        try #require(String(data: JSONEncoder().encode(value), encoding: .utf8))
    }

    /// Create a stream footer with the supplied counts.
    private func footer(nodes: Int = 1025, initials: Int = 0, edges: Int = 0) throws -> String {
        try self.line(
            KripkeStructureFooter(type: "end", nodeCount: nodes, initialNodeCount: initials, edgeCount: edges)
        )
    }

    /// Create malformed suffixes whose footer counts otherwise match their records.
    private func invalidSuffixes(ids: [UUID], nodes: [Node]) throws -> [[String]] {
        let initial = try self.line(KripkeStructureInitialRecord(type: "initial", nodeID: ids[0]))
        let initials = try ids.map {
            try self.line(KripkeStructureInitialRecord(type: "initial", nodeID: $0))
        }
        let cost = self.edge(nodes[1]).cost
        let validEdge = KripkeStructureEdgeRecord(
            type: "edge",
            sourceID: ids[0],
            targetID: ids[1],
            cost: cost
        )
        let invalidSource = KripkeStructureEdgeRecord(
            type: "edge",
            sourceID: UUID(),
            targetID: ids[1],
            cost: cost
        )
        let invalidTarget = KripkeStructureEdgeRecord(
            type: "edge",
            sourceID: ids[0],
            targetID: UUID(),
            cost: cost
        )
        let duplicateID = try self.line(
            KripkeStructureNodeRecord(type: "node", id: ids[0], node: try self.node(2000))
        )
        let duplicateNode = try self.line(KripkeStructureNodeRecord(type: "node", id: UUID(), node: nodes[0]))
        return try [
            [duplicateID, self.footer(nodes: 1026)],
            [duplicateNode, self.footer(nodes: 1026)],
            [initial, initial, self.footer(initials: 2)],
            initials + [initial, self.footer(initials: 1026)],
            [self.line(invalidSource), self.footer(edges: 1)],
            [self.line(invalidTarget), self.footer(edges: 1)],
            [self.line(validEdge), self.footer()],
            [self.footer(), self.footer()],
        ]
    }

    /// Verify the property sort preserves the existing persisted identity key.
    @Test("SQLite identity keys preserve the original property ordering.")
    func identityKeyCompatibility() throws {
        let names = ["Zulu", "alpha", "BRAVO", "delta", "Charlie", "xray", "Echo", "foxtrot"]
        var properties: [VariableName: SignalLiteral] = [:]
        for name in names {
            properties[try #require(VariableName(rawValue: name))] = .integer(value: 42)
        }
        let state = try #require(VariableName(rawValue: "StartState"))
        let node = Node(
            type: .read,
            currentState: state,
            executeOnEntry: true,
            nextState: state,
            properties: properties
        )
        var fields = ["read", "startstate", "true", "startstate"]
        for name in properties.keys.sorted() {
            fields.append(name.rawValue.lowercased())
            fields.append("integer:42")
        }
        let encoder = SQLiteStore.makeEncoder()
        #expect(try SQLiteStore.key(node, encoder: encoder) == encoder.encode(fields))
    }

    /// Verify complete graph fidelity across batch boundaries.
    @Test("SQLite stream import preserves multiple batches of nodes, initials, and edges.")
    func batchRoundTrip() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("graph.jsonl")
        let source = InMemoryStore()
        let nodes = try (0...1024).map { try self.node($0) }
        let edgeLists = nodes.indices.map { index in
            [self.edge(nodes[(index + 1) % nodes.count], cost: UInt(index % 3 + 1))]
        }
        let ids = try await source.addNodesAndEdges(nodes: nodes, edges: edgeLists).map(\.id)
        try await source.makeInitial(nodes: ids)
        try await source.writeJSONLines(to: file)
        let restored = try await SQLiteStore(contentsOfJSONLines: file)
        #expect(try await restored.nodeCount == nodes.count)
        #expect(try await restored.initialNodeCount == nodes.count)
        #expect(try await restored.edgeCount == nodes.count)
        #expect(try await restored.ids(nodes: nodes) == ids.map { Optional($0) })
        #expect(try await restored.nodes(ids: ids).map(\.node) == nodes)
        for index in ids.indices {
            #expect(try await restored.isInitial(node: ids[index]))
            let edges = try await restored.edges(node: ids[index]).legacyEdges
            #expect(Set(edges) == Set(edgeLists[index]))
        }
        await restored.close()
    }

    /// Verify parallel preparation retains streamed insertion order.
    @Test("SQLite stream import preserves node order across batches.")
    func preservesNodeOrder() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("ordered.jsonl")
        let nodes = try (0...1024).map { try self.node($0) }
        let ids = nodes.map { _ in UUID() }
        let header = try self.line(
            KripkeStructureHeader(type: "header", format: "KripkeStructureJSONLines", version: 1)
        )
        let records = try zip(ids, nodes)
            .map {
                try self.line(KripkeStructureNodeRecord(type: "node", id: $0.0, node: $0.1))
            }
        try Data(([header] + records + [self.footer()]).joined(separator: "\n").utf8).write(to: file)
        let store = try await SQLiteStore(contentsOfJSONLines: file)
        #expect(try await store.nodes(after: nil, limit: 1026).items.map(\.node) == nodes)
        #expect(try await store.ids(nodes: nodes) == ids.map { Optional($0) })
        await store.close()
    }

    /// Verify duplicate IDs and unrelated SQLite failures remain distinguishable.
    @Test("SQLite import reports duplicate IDs and preserves other constraint errors.")
    func nodeInsertErrors() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("constraints.sqlite")
        let store = try SQLiteStore(fileURL: file)
        let encoder = SQLiteStore.makeEncoder()
        let id = UUID()
        let first = try SQLiteImportedNode(
            id: id,
            prepared: SQLitePreparedNode(node: self.node(0), encoder: encoder)
        )
        let duplicate = try SQLiteImportedNode(
            id: id,
            prepared: SQLitePreparedNode(node: self.node(1), encoder: encoder)
        )
        do {
            try await store.importNodes([first, duplicate])
            Issue.record("Expected duplicate UUID rejection.")
        } catch StorageError.invalidInput(let message) {
            #expect(message == "Node or UUID already exists in storage.")
        }
        #expect(try await store.nodeCount == 0)
        try await store.importNodes([first])
        let connection = try SQLiteConnection(path: file.path)
        try connection.execute(
            "CREATE TRIGGER reject_node BEFORE INSERT ON nodes BEGIN SELECT RAISE(ABORT, 'test failure'); END"
        )
        let other = try SQLiteImportedNode(
            id: UUID(),
            prepared: SQLitePreparedNode(node: self.node(2), encoder: encoder)
        )
        await #expect(throws: SQLiteStoreError.self) { try await store.importNodes([other]) }
        #expect(try await store.nodeCount == 1)
        await store.close()
    }

    /// Verify invalid data also removes already committed batches.
    @Test("SQLite stream import rejects invalid records and clears committed batches.")
    func rejectsInvalidBatches() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("graph.jsonl")
        let ids = (0...1024).map { _ in UUID() }
        let nodes = try (0...1024).map { try self.node($0) }
        let header = try self.line(
            KripkeStructureHeader(type: "header", format: "KripkeStructureJSONLines", version: 1)
        )
        let records = try zip(ids, nodes)
            .map {
                try self.line(KripkeStructureNodeRecord(type: "node", id: $0.0, node: $0.1))
            }
        for suffix in try self.invalidSuffixes(ids: ids, nodes: nodes) {
            try Data(([header] + records + suffix).joined(separator: "\n").utf8).write(to: file)
            let store = try SQLiteStore()
            await #expect(throws: (any Error).self) {
                try await KripkeStructureStoreJSONLinesImporter.load(
                    from: file,
                    into: store,
                    decoder: JSONDecoder()
                )
            }
            #expect(try await store.nodeCount == 0)
            #expect(try await store.initialNodeCount == 0)
            #expect(try await store.edgeCount == 0)
            await store.close()
        }
    }

    /// Verify the caller's custom decoding strategy is honored.
    @Test("SQLite stream import honors custom JSON key decoding.")
    func customDecoder() async throws {
        let directory = try self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("snake.jsonl")
        let source = try SQLiteStore()
        let first = try self.node(0)
        let target = try self.node(1)
        let ids = try await source.addNodesAndEdges(nodes: [first], edges: [[self.edge(target)]]).map(\.id)
        try await source.makeInitial(nodes: ids)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        try await source.writeJSONLines(to: file, encoder: encoder)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .custom { path in
            guard let key = path.last else { return JSONKey("") }
            let parts = key.stringValue.split(separator: "_")
            guard let first = parts.first else { return key }
            let converted =
                String(first)
                + parts.dropFirst()
                .map { part in
                    part == "id" ? "ID" : part.capitalized
                }
                .joined()
            return JSONKey(converted)
        }
        let restored = try await SQLiteStore(contentsOfJSONLines: file, decoder: decoder)
        #expect(try await restored.id(node: first) == ids[0])
        #expect(try await restored.isInitial(node: ids[0]))
        #expect(try await restored.edges(node: ids[0]).legacyEdges == [self.edge(target)])
        await restored.close()
        await source.close()
    }
}
