import Foundation
import Testing
import VHDLKripkeStructures
@testable import VHDLKripkeStructureStorage
import VHDLParsing

/// Tests for incremental store export.
@Suite
struct KripkeStructureStoreExportTests {

    /// Create a node with one integer-valued property.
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

    /// Create an edge with a fixed, non-zero time cost.
    private func makeEdge(target: Node) -> Edge {
        Edge(
            target: target,
            cost: Cost(
                time: ScientificQuantity(coefficient: 1, exponent: 0),
                energy: ScientificQuantity(coefficient: 0, exponent: 0)
            )
        )
    }

    /// Create a temporary directory for export fixtures.
    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Verify export record ordering, counts, and encoder behavior.
    @Test("Export writes a versioned JSON Lines graph in pages.")
    func testExportRecords() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("graph.jsonl")
        let store = InMemoryStore()
        let first = try makeNode(1)
        let second = try makeNode(2)
        let edge = makeEdge(target: second)
        let ids = try await store.addNodesAndEdges(nodes: [first, second], edges: [[edge], []]).map(\.id)
        try await store.makeInitial(node: ids[0])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        try await store.writeJSONLines(to: fileURL, encoder: encoder, pageSize: 1)

        let content = try String(contentsOf: fileURL, encoding: .utf8)
        let lines = content.split(separator: "\n").map(String.init)
        #expect(lines.count == 6)
        let records = try lines.map { line throws -> [String: Any] in
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8))
            guard let record = object as? [String: Any] else {
                throw StorageError.corruptedStore(message: "Export record must be a JSON object.")
            }
            return record
        }
        #expect(
            records.compactMap { $0["type"] as? String } == [
                "header", "node", "node", "initial", "edge", "end",
            ]
        )
        #expect(records[0]["format"] as? String == "KripkeStructureJSONLines")
        #expect(records[0]["version"] as? Int == 1)
        #expect(records[5]["nodeCount"] as? Int == 2)
        #expect(records[5]["initialNodeCount"] as? Int == 1)
        #expect(records[5]["edgeCount"] as? Int == 1)
        #expect(encoder.outputFormatting.contains(.prettyPrinted))
        #expect(lines.allSatisfy { !$0.contains("\r") })
    }

    /// Verify invalid export options do not replace an existing destination.
    @Test("Failed export preserves the existing destination file.")
    func testFailedExportPreservesDestination() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("graph.jsonl")
        let original = Data("existing graph".utf8)
        try original.write(to: fileURL)
        let store = InMemoryStore()

        await #expect(throws: (any Error).self) {
            try await store.writeJSONLines(to: fileURL, pageSize: 0)
        }

        #expect(try Data(contentsOf: fileURL) == original)
    }

    /// Verify empty stores export only the header and zero-count footer records.
    @Test("Empty stores export a header and zero-count footer.")
    func testEmptyStoreExport() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("empty.jsonl")
        let store = InMemoryStore()

        try await store.writeJSONLines(to: fileURL, pageSize: 1)

        let lines = try String(contentsOf: fileURL, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        let header = try #require(
            try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        )
        let footer = try #require(
            try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any]
        )
        #expect(header["type"] as? String == "header")
        #expect(footer["type"] as? String == "end")
        #expect(footer["nodeCount"] as? Int == 0)
        #expect(footer["initialNodeCount"] as? Int == 0)
        #expect(footer["edgeCount"] as? Int == 0)
    }

    /// Verify non-file URLs and missing parent directories are rejected before replacement.
    @Test("Exporter rejects non-file URLs and destinations with missing parents.")
    func testInvalidExportDestinations() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InMemoryStore()
        let remoteURL = try #require(URL(string: "https://example.com/graph.jsonl"))
        let missingParentURL = directory.appendingPathComponent("missing/graph.jsonl")

        await #expect(throws: (any Error).self) {
            try await store.writeJSONLines(to: remoteURL)
        }
        await #expect(throws: (any Error).self) {
            try await store.writeJSONLines(to: missingParentURL)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    /// Verify a node read failure preserves the destination and removes the temporary export.
    @Test("Mid-export read failures preserve the destination and remove temporary files.")
    func testReadFailurePreservesDestination() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("graph.jsonl")
        let original = Data("existing graph".utf8)
        try original.write(to: fileURL)
        let store = InMemoryStore()
        let id = try await store.addNode(node: makeNode(1))
        await store.removePayloadForExportTesting(id)

        await #expect(throws: (any Error).self) { try await store.writeJSONLines(to: fileURL) }

        #expect(try Data(contentsOf: fileURL) == original)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: directory.path)
                == [fileURL.lastPathComponent]
        )
    }

    /// Verify a successful export replaces an existing destination atomically.
    @Test("Successful export atomically replaces an existing destination.")
    func testExportReplacesDestination() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("graph.jsonl")
        try Data("old graph".utf8).write(to: fileURL)
        let store = InMemoryStore()
        let node = try makeNode(1)
        _ = try await store.addNode(node: node)

        try await store.writeJSONLines(to: fileURL)

        let firstLine = try String(contentsOf: fileURL, encoding: .utf8).split(separator: "\n").first
        let header = try #require(firstLine)
        let record = try JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: Any]
        #expect(record?["type"] as? String == "header")
    }

    /// Verify streamed import reconstructs graph values and stable identifiers.
    @Test("In-memory stores can be initialized from streamed JSON Lines files.")
    func testStoreImportRoundTrip() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("graph.jsonl")
        let source = InMemoryStore()
        let nodes = try (1...3).map { try makeNode($0) }
        let edges = [
            [makeEdge(target: nodes[1])],
            [makeEdge(target: nodes[2])],
            [makeEdge(target: nodes[0])],
        ]
        let ids = try await source.addNodesAndEdges(nodes: nodes, edges: edges).map(\.id)
        try await source.makeInitial(nodes: [ids[0], ids[2]])
        let sourceGraph = try await KripkeStructure(store: source, pageSize: 1)

        try await source.writeJSONLines(to: fileURL, pageSize: 1)
        let restored = try await InMemoryStore(contentsOfJSONLines: fileURL)
        let restoredGraph = try await KripkeStructure(store: restored, pageSize: 1)

        #expect(Set(restoredGraph.nodes) == Set(sourceGraph.nodes))
        #expect(Set(restoredGraph.edges.keys) == Set(sourceGraph.edges.keys))
        for (node, edges) in sourceGraph.edges {
            #expect(Set(restoredGraph.edges[node] ?? []) == Set(edges))
        }
        #expect(restoredGraph.initialStates == sourceGraph.initialStates)
        #expect(try await restored.ids(nodes: nodes) == ids)
    }

    /// Verify import flushes a high-degree source as bounded edge batches.
    @Test("Importer flushes high-degree source edges in bounded batches.")
    func testImportHighDegreeSource() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("high-degree.jsonl")
        let store = InMemoryStore()
        let targets = try (1...1025).map { try makeNode($0) }
        let source = try makeNode(2000)
        let sourceID = try await store.addNode(node: source)
        let edges = targets.map { makeEdge(target: $0) }
        let targetIDs = try await store.addEdges(node: sourceID, edges: edges).map(\.id)
        #expect(try await store.nodes(ids: targetIDs).map(\.node) == targets)

        try await store.writeJSONLines(to: fileURL, pageSize: 1)
        let restored = try await InMemoryStore(contentsOfJSONLines: fileURL)

        #expect(try await restored.edges(node: sourceID).edges.count == targets.count)
        #expect(Set(try await restored.edges(node: sourceID).legacyEdges) == Set(edges))
        #expect(try await restored.ids(nodes: targets) == targetIDs.map { Optional($0) })
    }

    /// Verify malformed or incomplete JSON Lines files are rejected.
    @Test("In-memory import rejects unsupported and incomplete JSON Lines files.")
    func testStoreImportRejectsMalformedFiles() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("graph.jsonl")
        let malformedFiles = [
            "",
            #"{"type":"header","format":"Other","version":1}"#,
            #"{"type":"header","format":"KripkeStructureJSONLines","version":1}"#,
            "\n",
            "not-json\n",
        ]

        for contents in malformedFiles {
            try Data(contents.utf8).write(to: fileURL)
            await #expect(throws: (any Error).self) {
                try await InMemoryStore(contentsOfJSONLines: fileURL)
            }
        }
    }
}

/// Add helpers.
extension InMemoryStore {

    /// Remove a node payload while leaving its indexes intact to induce an export read failure.
    fileprivate func removePayloadForExportTesting(_ id: UUID) {
        self.nodes[id] = nil
    }
}
