import Foundation
import VHDLKripkeStructures

/// A ``KripkeStructureStore`` that exists in memory.
public actor InMemoryStore: KripkeStructureStore {
    /// The edges of the kripke structure.
    @usableFromInline var edges: [UUID: Set<Edge>] = [:]

    /// The first node.
    @usableFromInline var firstNode: UUID?

    /// The last node.
    @usableFromInline var lastNode: UUID?

    /// The nodes of the kripke structure.
    @usableFromInline var nodes: [UUID: Node] = [:]

    /// The id's of each node.
    @usableFromInline var ids: [Node: NodeLinkedList] = [:]

    /// The initial nodes.
    @usableFromInline var initialNodes: [UUID] = []

    /// Construct an in-memory store.
    @inlinable
    public init() {}

    /// Add edges to a node.
    @inlinable
    public func addEdges(node: UUID, edges: [Edge]) async throws(StorageError) {
        guard self.nodes[node] != nil else {
            throw StorageError.invalidInput(message: "Adding edges to a node that doesn't exist.")
        }
        self.edges[node, default: []].formUnion(edges)
    }

    /// Add edges to miltiple nodes.
    @inlinable
    public func addEdges(nodes: [UUID], edges: [[Edge]]) async throws(StorageError) {
        guard nodes.count == edges.count else {
            throw StorageError.invalidInput(
                message: "The number of nodes must match the number of edges arrays."
            )
        }
        for (node, edgeArray) in zip(nodes, edges) {
            try await self.addEdges(node: node, edges: edgeArray)
        }
    }

    /// Add or get a node to the storage.
    @inlinable
    public func addNode(node: Node) async throws(StorageError) -> UUID {
        if let id = self.ids[node] {
            return id.current
        }
        let id = UUID()
        let previousNode: UUID?
        if self.firstNode != nil {
            previousNode = self.lastNode
        } else {
            self.firstNode = id
            previousNode = nil
        }
        if let lastNode = self.lastNode {
            guard let node = self.nodes[lastNode] else {
                throw StorageError.invalidInput(message: "Last node does not exist in storage.")
            }
            self.ids[node]?.next = id
        }
        self.lastNode = id
        let nodeLinkedList = NodeLinkedList(current: id, previous: previousNode, next: nil)
        self.nodes[id] = node
        self.ids[node] = nodeLinkedList
        return id
    }

    /// Add or get multiple nodes to the storage.
    @inlinable
    public func addNodes(nodes: [Node]) async throws(StorageError) -> [UUID] {
        var ids: [UUID] = []
        for node in nodes {
            let id = try await self.addNode(node: node)
            ids.append(id)
        }
        return ids
    }

    /// Add multiple nodes with their corresponding edges to the storage.
    @inlinable
    public func addNodesAndEdges(nodes: [Node], edges: [[Edge]]) async throws(StorageError) -> [UUID] {
        guard nodes.count == edges.count else {
            throw StorageError.invalidInput(
                message: "The number of nodes must match the number of edges arrays."
            )
        }
        var ids: [UUID] = []
        for (node, edgeArray) in zip(nodes, edges) {
            let id = try await self.addNode(node: node)
            try await self.addEdges(node: id, edges: edgeArray)
            ids.append(id)
        }
        return ids
    }

    /// Get all edges for a node.
    @inlinable
    public func edges(node: UUID) async throws(StorageError) -> [Edge] {
        Array(self.edges[node] ?? [])
    }

    /// Get all edges for multiple nodes.
    @inlinable
    public func edges(nodes: [UUID]) async throws(StorageError) -> [[Edge]] {
        var result: [[Edge]] = []
        for node in nodes {
            result.append(try await self.edges(node: node))
        }
        return result
    }

    /// Get all edges for nodes after a given cursor with a limit.
    @inlinable
    public func edges(after cursor: StoreCursor?, limit: Int) async throws(StorageError) -> StorePage<
        EdgeView
    > {
        guard limit > 0 else {
            throw StorageError.invalidInput(message: "Limit must be positive.")
        }
        var node: UUID?
        if let cursor {
            node = try cursor.asUUID
        } else if let firstNode = self.firstNode {
            node = firstNode
        } else {
            return StorePage(items: [], nextCursor: nil)
        }
        var processedNodes = 0
        var views: [EdgeView] = []
        repeat {
            guard let unwrappedNode = node else {
                break
            }
            guard let nodeObj = self.nodes[unwrappedNode], let linkedList = self.ids[nodeObj] else {
                throw StorageError.corruptedStore(message: "Missing node at ID \(unwrappedNode)")
            }
            let edges = Array(self.edges[unwrappedNode] ?? [])
            views.append(EdgeView(node: nodeObj, nodeId: unwrappedNode, edges: edges))
            processedNodes += 1
            node = linkedList.next
        } while processedNodes < limit
        let nextCursor = node.map { StoreCursor(id: $0) }
        return StorePage(items: views, nextCursor: nextCursor)
    }

    /// Check if a node exists in the storage.
    @inlinable
    public func exists(node: Node) async throws(StorageError) -> Bool {
        (try await self.id(node: node)) != nil
    }

    /// Get the ID for a given node if it exists in the store.
    @inlinable
    public func id(node: Node) async throws(StorageError) -> UUID? {
        self.ids[node]?.current
    }

    /// Get the IDs for multiple nodes if they exist in the store.
    @inlinable
    public func ids(nodes: [Node]) async throws(StorageError) -> [UUID?] {
        var results: [UUID?] = []
        for node in nodes {
            results.append(try await self.id(node: node))
        }
        return results
    }

    /// Get all initial nodes.
    @inlinable
    public func initialNodes(after cursor: StoreCursor?, limit: Int) async throws(StorageError) -> StorePage<
        Node
    > {
        guard limit > 0 else {
            throw StorageError.invalidInput(message: "Limit must be positive.")
        }
        guard !self.initialNodes.isEmpty else {
            guard cursor == nil else {
                throw StorageError.invalidInput(message: "Cursor points to non-existent data.")
            }
            return StorePage(items: [], nextCursor: nil)
        }
        let startIndex: Int
        if let cursor {
            startIndex = try cursor.asInt
        } else {
            startIndex = 0
        }
        guard startIndex >= self.initialNodes.startIndex, startIndex < self.initialNodes.endIndex
        else {
            throw StorageError.invalidInput(message: "Cursor out of bounds.")
        }
        let endIndex = startIndex + min(self.initialNodes.count - startIndex, limit)
        let nodes = try self.initialNodes[startIndex..<endIndex]
            .map { node throws(StorageError) -> Node in
                guard let node = self.nodes[node] else {
                    throw StorageError.corruptedStore(message: "Missing node at ID \(node)")
                }
                return node
            }
        let cursor = endIndex != self.initialNodes.endIndex ? StoreCursor(index: endIndex) : nil
        return StorePage(items: nodes, nextCursor: cursor)
    }

    /// Whether a node is marked as an initial node in the store.
    @inlinable
    public func isInitial(node: UUID) async throws(StorageError) -> Bool {
        guard self.nodes[node] != nil else {
            throw StorageError.invalidInput(message: "Node with ID \(node) does not exist.")
        }
        return self.initialNodes.contains(node)
    }

    /// Mark a node as an initial node in the store.
    @inlinable
    public func makeInitial(node: UUID) async throws(StorageError) {
        guard !(try await self.isInitial(node: node)) else {
            return
        }
        self.initialNodes.append(node)
    }

    /// Mark multiple nodes as initial nodes in the store.
    @inlinable
    public func makeInitial(nodes: [UUID]) async throws(StorageError) {
        let invalidNodes = nodes.filter { self.nodes[$0] == nil }
        guard invalidNodes.isEmpty else {
            throw StorageError.invalidInput(
                message:
                    "One or more nodes do not exist: "
                    + "\(invalidNodes.map(\.uuidString).joined(separator: "\n"))"
            )
        }
        let nodesSet = Set(nodes)
        let matchingNodes = self.initialNodes.filter { nodesSet.contains($0) }
        let newNodes = Array(nodesSet.subtracting(matchingNodes))
        self.initialNodes.append(contentsOf: newNodes)
    }

    /// Retrieve nodes by their UUIDs.
    @inlinable
    public func nodes(ids: [UUID]) async throws(StorageError) -> [Node] {
        try ids.map { id throws(StorageError) -> Node in
            guard let node = self.nodes[id] else {
                throw StorageError.corruptedStore(message: "Missing node at ID \(id)")
            }
            return node
        }
    }

    /// Fetch all nodes after the given cursor, up to the specified limit.
    @inlinable
    public func nodes(after cursor: StoreCursor?, limit: Int) async throws(StorageError) -> StorePage<Node> {
        guard limit > 0 else {
            throw StorageError.invalidInput(message: "Limit must be positive.")
        }
        var nextId: UUID?
        if let cursor {
            nextId = try cursor.asUUID
        } else if let firstNode = self.firstNode {
            nextId = firstNode
        } else {
            return StorePage(items: [], nextCursor: nil)
        }
        var nodes: [Node] = []
        var processedItems = 0
        repeat {
            guard let id = nextId else {
                break
            }
            guard let node = self.nodes[id], let linkedList = self.ids[node] else {
                throw StorageError.corruptedStore(message: "Missing node at ID \(id)")
            }
            nodes.append(node)
            processedItems += 1
            nextId = linkedList.next
        } while processedItems < limit
        let nextCursor = nextId.map { StoreCursor(id: $0) }
        return StorePage(items: nodes, nextCursor: nextCursor)
    }

    /// Reset the store by removing all nodes, edges, and initial nodes.
    @inlinable
    public func reset() async throws(StorageError) {
        self.edges.removeAll()
        self.nodes.removeAll()
        self.firstNode = nil
        self.lastNode = nil
        self.ids.removeAll()
        self.initialNodes.removeAll()
    }

}

/// Add integer conversion helper for cursor.
extension StoreCursor {
    /// The cursor as a uuid.
    @inlinable var asUUID: UUID {
        get throws(StorageError) {
            guard self.token.count == MemoryLayout<uuid_t>.size else {
                throw StorageError.invalidInput(message: "Malformed cursor.")
            }
            return try self.token.withUnsafeBytes {
                // swiftlint:disable:next closure_parameter_position
                (pointer: UnsafeRawBufferPointer) throws(StorageError) -> UUID in
                let uuid = pointer.loadUnaligned(as: uuid_t.self)
                return UUID(uuid: uuid)
            }
        }
    }

    /// The cursor as an index.
    @inlinable var asInt: Int {
        get throws(StorageError) {
            guard self.token.count == MemoryLayout<Int>.size else {
                throw StorageError.invalidInput(message: "Malformed cursor.")
            }
            return try self.token.withUnsafeBytes {
                // swiftlint:disable:next closure_parameter_position
                (pointer: UnsafeRawBufferPointer) throws(StorageError) -> Int in
                pointer.loadUnaligned(as: Int.self)
            }
        }
    }

    /// Create a cursor from an index.
    @inlinable
    init(index: Int) {
        var indexCopy = index
        self.init(token: withUnsafeBytes(of: &indexCopy) { Data($0) })
    }

    /// Construct from uuid.
    @inlinable
    init(id: UUID) {
        self.init(token: withUnsafeBytes(of: id.uuid) { Data($0) })
    }
}

/// A linked list representation of nodes using UUIDs.
@usableFromInline
struct NodeLinkedList {
    /// The current node's UUID.
    @usableFromInline var current: UUID

    /// The previous node's UUID, if any.
    @usableFromInline var previous: UUID?

    /// The next node's UUID, if any.
    @usableFromInline var next: UUID?

    /// Initialize a linked list node with the given current, previous, and next UUIDs.
    @inlinable
    init(current: UUID, previous: UUID?, next: UUID?) {
        self.current = current
        self.previous = previous
        self.next = next
    }
}
