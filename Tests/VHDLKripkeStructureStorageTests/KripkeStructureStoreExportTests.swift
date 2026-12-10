import Foundation
import Testing
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLParsing

/// Tests for incremental store export.
@Suite
struct KripkeStructureStoreExportTests {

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

    private func makeEdge(target: Node) -> Edge {
        Edge(
            target: target,
            cost: Cost(
                time: ScientificQuantity(coefficient: 1, exponent: 0),
                energy: ScientificQuantity(coefficient: 0, exponent: 0)
            )
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("Export writes a versioned JSON Lines graph in pages.")
    func testExportRecords() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("graph.jsonl")
        let store = InMemoryStore()
        let first = try makeNode(1)
        let second = try makeNode(2)
        let edge = makeEdge(target: second)
        let ids = try await store.addNodesAndEdges(nodes: [first, second], edges: [[edge], []])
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
}
