import Foundation
import Testing
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLParsing

/// Tests for edge views.
@Suite
struct EdgeViewTests {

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
    private func makeEdge(target: Node, cost: UInt) -> Edge {
        Edge(
            target: target,
            cost: Cost(
                time: ScientificQuantity(coefficient: cost, exponent: 0),
                energy: ScientificQuantity(coefficient: 0, exponent: 0)
            )
        )
    }

    /// Verify initialization preserves the source and ordered transitions.
    @Test("Edge views retain their source, identifier, and ordered edges.")
    func testEdgeViewInitialisation() throws {
        let source = try makeNode(0)
        let first = makeEdge(target: try makeNode(1), cost: 1)
        let second = makeEdge(target: try makeNode(2), cost: 2)
        let id = UUID()
        let view = EdgeView(node: source, nodeId: id, edges: [first, second])

        #expect(view.node == source)
        #expect(view.nodeId == id)
        #expect(view.edges == [first, second])
        #expect(EdgeView(node: source, nodeId: id, edges: []).edges.isEmpty)
    }

    /// Verify equality and hashing account for all stored properties.
    @Test("Edge-view equality and hashing include each stored property.")
    func testEdgeViewEqualityAndHashing() throws {
        let source = try makeNode(0)
        let otherSource = try makeNode(1)
        let first = makeEdge(target: otherSource, cost: 1)
        let second = makeEdge(target: try makeNode(2), cost: 2)
        let id = UUID()
        let view = EdgeView(node: source, nodeId: id, edges: [first, second])
        let equal = EdgeView(node: try makeNode(0), nodeId: id, edges: [first, second])

        #expect(view == equal)
        #expect(Set([view, equal]).count == 1)
        #expect(view != EdgeView(node: otherSource, nodeId: id, edges: [first, second]))
        #expect(view != EdgeView(node: source, nodeId: UUID(), edges: [first, second]))
        #expect(view != EdgeView(node: source, nodeId: id, edges: [second, first]))
        #expect(view != EdgeView(node: source, nodeId: id, edges: [first]))
    }

    /// Verify edge views encode and decode, including empty and repeated edge lists.
    @Test("Edge views survive Codable round trips.")
    func testEdgeViewCodable() throws {
        let source = try makeNode(0)
        let edge = makeEdge(target: try makeNode(1), cost: 1)
        let views = [
            EdgeView(node: source, nodeId: UUID(), edges: []),
            EdgeView(node: source, nodeId: UUID(), edges: [edge, edge]),
        ]
        for view in views {
            let data = try JSONEncoder().encode(view)
            #expect(try JSONDecoder().decode(EdgeView.self, from: data) == view)
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(EdgeView.self, from: Data("{}".utf8))
        }
    }
}
