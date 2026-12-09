import Foundation
import VHDLKripkeStructures

public protocol KripkeStructureStore: Actor {

    var initialNodes: [UUID] { get async throws }

    func addEdges(node: UUID, edges: [Edge]) async throws

    func addEdges(nodes: [UUID], edges: [[Edge]]) async throws

    func addNode(node: Node) async throws -> UUID

    func addNodes(nodes: [Node]) async throws -> [UUID]

    func edges(node: UUID) async throws -> [Edge]

    func edges(nodes: [UUID]) async throws -> [[Edge]]

    func exists(node: Node) async throws -> Bool

    func id(node: Node) async throws -> UUID

    func ids(nodes: [Node]) async throws -> [UUID]

    func makeInitial(node: UUID) async throws

    func makeInitial(nodes: [UUID]) async throws

    func nodes(ids: [UUID]) async throws -> [Node]

    func reset() async throws

}
