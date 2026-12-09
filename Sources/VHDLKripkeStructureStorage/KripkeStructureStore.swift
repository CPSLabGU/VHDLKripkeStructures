import Foundation
import VHDLKripkeStructures

public protocol KripkeStructureStore: Sendable {

    func addEdges(node: UUID, edges: [Edge]) async throws

    func addEdges(nodes: [UUID], edges: [[Edge]]) async throws

    func addNode(node: Node) async throws -> UUID

    func addNodes(nodes: [Node]) async throws -> [UUID]

    func addNodesAndEdges(nodes: [Node], edges: [[Edge]]) async throws -> [UUID]

    func edges(node: UUID) async throws -> [Edge]

    func edges(nodes: [UUID]) async throws -> [[Edge]]

    func edges(pageSize: Int, page: Int) async throws -> [EdgeView]

    func exists(node: Node) async throws -> Bool

    func id(node: Node) async throws -> UUID?

    func ids(nodes: [Node]) async throws -> [UUID?]

    func initialNodes(pageSize: Int, page: Int) async throws -> [Node]

    func makeInitial(node: UUID) async throws

    func makeInitial(nodes: [UUID]) async throws

    func nodes(ids: [UUID]) async throws -> [Node]

    func nodes(pageSize: Int, page: Int) async throws -> [Node]

    func reset() async throws

}

public struct EdgeView {

    public let node: Node

    public let nodeId: UUID

    public let edges: [Edge]

}
