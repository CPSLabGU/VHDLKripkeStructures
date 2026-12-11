import Foundation
import Testing
import VHDLKripkeStructures
@testable import VHDLKripkeStructureStorage
import VHDLParsing

/// Exercises defensive recovery paths in the in-memory backend using test-only corruption.
@Suite
struct InMemoryStoreCoverageTests {

    /// Create a node with a unique integer-valued property.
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

    /// Create a predictable edge for a node.
    private func makeEdge(target: Node) -> Edge {
        Edge(
            target: target,
            cost: Cost(
                time: ScientificQuantity(coefficient: 1, exponent: 0),
                energy: ScientificQuantity(coefficient: 0, exponent: 0)
            )
        )
    }

    /// Verify append operations reject a missing stored tail and run their recovery paths.
    @Test("In-memory append operations report missing tail nodes.")
    func testAppendOperationsWithMissingTail() async throws {
        for operation in 0..<6 {
            let store = InMemoryStore()
            let source = try makeNode(0)
            let tail = try makeNode(1)
            let target = try makeNode(2)
            let sourceID = try await store.addNode(node: source)
            let tailID = try await store.addNode(node: tail)
            await store.removeNodePayloadForTesting(tailID)

            switch operation {
            case 0:
                await #expect(throws: (any Error).self) {
                    try await store.addEdges(node: sourceID, edges: [self.makeEdge(target: target)])
                }
            case 1:
                await #expect(throws: (any Error).self) {
                    try await store.addEdges(
                        nodes: [sourceID],
                        edges: [[self.makeEdge(target: target)]]
                    )
                }
            case 2:
                await #expect(throws: (any Error).self) { try await store.addNodes(nodes: [target]) }
            case 3:
                await #expect(throws: (any Error).self) {
                    try await store.addNodesAndEdges(nodes: [source, target], edges: [[], []])
                }
            case 4:
                await #expect(throws: (any Error).self) {
                    try await store.load(
                        structure: KripkeStructure(nodes: [target], edges: [:], initialStates: [])
                    )
                }
            default:
                await #expect(throws: (any Error).self) {
                    try await store.addNode(node: target, withID: UUID())
                }
            }
        }
    }

    /// Verify node, edge, and initial pages detect missing payloads referenced by their indexes.
    @Test("In-memory pages report missing indexed node payloads.")
    func testPagesWithMissingNodePayloads() async throws {
        let node = try makeNode(1)
        let nodeStore = InMemoryStore()
        let nodeID = try await nodeStore.addNode(node: node)
        await nodeStore.removeNodePayloadForTesting(nodeID)
        await #expect(throws: (any Error).self) {
            try await nodeStore.nodes(after: nil, limit: 1)
        }
        await #expect(throws: (any Error).self) {
            try await nodeStore.nodes(ids: [nodeID])
        }

        let initialStore = InMemoryStore()
        let initialID = try await initialStore.addNode(node: node)
        try await initialStore.makeInitial(node: initialID)
        await initialStore.removeNodePayloadForTesting(initialID)
        await #expect(throws: (any Error).self) {
            try await initialStore.initialNodes(after: nil, limit: 1)
        }

        let edgeStore = InMemoryStore()
        let edgeID = try await edgeStore.addNode(node: node)
        await edgeStore.removeNodePayloadForTesting(edgeID)
        await #expect(throws: (any Error).self) {
            try await edgeStore.edges(after: nil, limit: 1)
        }
    }

    /// Verify malformed loads undo newly inserted edges and nodes before the failure.
    @Test("In-memory malformed loads roll back earlier edge mutations.")
    func testMalformedLoadRollsBackEdges() async throws {
        let store = InMemoryStore()
        let original = try makeNode(0)
        let added = try makeNode(1)
        let target = try makeNode(2)
        let originalID = try await store.addNode(node: original)
        let edge = makeEdge(target: target)
        var orderedEdges: [Node: [Edge]]?
        for value in 10..<110 {
            let missing = try makeNode(value)
            let candidate: [Node: [Edge]] = [added: [edge], missing: [edge]]
            if Array(candidate.keys).first == added {
                orderedEdges = candidate
                break
            }
        }
        let edges = try #require(orderedEdges)
        let malformed = KripkeStructure(nodes: [added], edges: edges, initialStates: [added])

        await #expect(throws: (any Error).self) { try await store.load(structure: malformed) }

        #expect(try await store.nodeCount == 1)
        #expect(try await store.edgeCount == 0)
        #expect(try await store.nodes(after: nil, limit: .max).items == [original])
        #expect(try await store.id(node: original) == originalID)
        let replacementID = try await store.addNode(node: added)
        #expect(try await store.nodes(ids: [replacementID]) == [added])
    }
}

extension InMemoryStore {

    /// Remove only the node payload, leaving its indexes intact to simulate store corruption.
    fileprivate func removeNodePayloadForTesting(_ id: UUID) {
        self.nodes[id] = nil
    }
}
