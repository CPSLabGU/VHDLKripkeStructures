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

    /// Create an edge view with a predictable cost.
    private func makeEdge(target: Node, cost: UInt, id: UUID = UUID()) -> EdgeView {
        EdgeView(
            target: NodeView(id: id, node: target),
            cost: Cost(
                time: ScientificQuantity(coefficient: cost, exponent: 0),
                energy: ScientificQuantity(coefficient: 0, exponent: 0)
            )
        )
    }

    /// Verify initialization preserves the source and ordered transitions.
    @Test("Edge pages retain their source, identifier, and ordered edges.")
    func testEdgePageInitialisation() throws {
        let source = NodeView(id: UUID(), node: try makeNode(0))
        let first = makeEdge(target: try makeNode(1), cost: 1)
        let second = makeEdge(target: try makeNode(2), cost: 2)
        let page = EdgePage(node: source, edges: [first, second])

        #expect(page.node == source)
        #expect(page.edges == [first, second])
        #expect(first.target.node == (try makeNode(1)))
        #expect(EdgePage(node: source, edges: []).edges.isEmpty)
    }

    /// Verify equality and hashing account for all stored properties.
    @Test("Edge-page equality and hashing include each stored property.")
    func testEdgePageEqualityAndHashing() throws {
        let id = UUID()
        let source = NodeView(id: id, node: try makeNode(0))
        let otherNode = try makeNode(1)
        let first = makeEdge(target: otherNode, cost: 1)
        let second = makeEdge(target: try makeNode(2), cost: 2)
        let page = EdgePage(node: source, edges: [first, second])
        let equal = EdgePage(node: NodeView(id: id, node: try makeNode(0)), edges: [first, second])

        #expect(page == equal)
        #expect(Set([page, equal]).count == 1)
        #expect(page != EdgePage(node: NodeView(id: id, node: otherNode), edges: [first, second]))
        #expect(page != EdgePage(node: NodeView(id: UUID(), node: source.node), edges: [first, second]))
        #expect(page != EdgePage(node: source, edges: [second, first]))
        #expect(page != EdgePage(node: source, edges: [first]))
        #expect(first != EdgeView(target: NodeView(id: UUID(), node: first.target.node), cost: first.cost))
    }

    /// Verify edge pages encode and decode, including empty and repeated edge lists.
    @Test("Edge pages survive Codable round trips.")
    func testEdgePageCodable() throws {
        let source = try makeNode(0)
        let edge = makeEdge(target: try makeNode(1), cost: 1)
        let pages = [
            EdgePage(node: NodeView(id: UUID(), node: source), edges: []),
            EdgePage(node: NodeView(id: UUID(), node: source), edges: [edge, edge]),
        ]
        for page in pages {
            let data = try JSONEncoder().encode(page)
            #expect(try JSONDecoder().decode(EdgePage.self, from: data) == page)
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(EdgePage.self, from: Data("{}".utf8))
        }
    }
}
