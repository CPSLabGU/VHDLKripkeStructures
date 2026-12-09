import Foundation
import VHDLKripkeStructures

/// A ``KripkeStructureStore`` that exists in memory.
public actor InMemoryStore: KripkeStructureStore {
    /// The edges of the kripke structure.
    @usableFromInline var edges: [UUID: Set<Edge>] = [:]

    /// The node order.
    @usableFromInline var nodeOrder: [UUID] = []

    /// The nodes of the kripke structure.
    @usableFromInline var nodes: [UUID: Node] = [:]

    /// The id's of each node.
    @usableFromInline var ids: [Node: UUID] = [:]

    /// The initial nodes.
    @usableFromInline var initialNodes: [UUID] = []

    /// Add edges to a node.
    @inlinable
    public func addEdges(node: UUID, edges: [Edge]) async throws(StorageError) {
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
            return id
        }
        let id = UUID()
        self.nodes[id] = node
        self.ids[node] = id
        self.nodeOrder.append(id)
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
    public func edges(after cursor: StoreCursor?, limit: Int) async throws(StorageError) -> StorePage<
        EdgeView
    > {
        guard !self.nodeOrder.isEmpty else {
            return StorePage(items: [], nextCursor: nil)
        }
        let startIndex: Int
        if let cursor {
            startIndex = try cursor.asInt
            guard startIndex >= 0 else {
                throw StorageError.invalidInput(message: "Malformed cursor provided.")
            }
        } else {
            startIndex = 0
        }
        let endIndex = min(startIndex + limit, self.nodeOrder.endIndex)
        let nodes = self.nodeOrder[startIndex..<endIndex]
        let views = try nodes.map { id throws(StorageError) -> EdgeView in
            guard let node = self.nodes[id] else {
                throw StorageError.corruptedStore(message: "Missing nodes in store.")
            }
            let edges = Array(self.edges[id] ?? [])
            return EdgeView(node: node, nodeId: id, edges: edges)
        }
        let cursor = endIndex != self.nodeOrder.endIndex ? StoreCursor(index: endIndex) : nil
        return StorePage(items: views, nextCursor: cursor)
    }

    /// Check if a node exists in the storage.
    public func exists(node: Node) async throws(StorageError) -> Bool {
        (try await self.id(node: node)) != nil
    }

    /// Get the ID for a given node if it exists in the store.
    public func id(node: Node) async throws(StorageError) -> UUID? {
        self.ids[node]
    }

    /// Get the IDs for multiple nodes if they exist in the store.
    public func ids(nodes: [Node]) async throws(StorageError) -> [UUID?] {
        var results: [UUID?] = []
        for node in nodes {
            results.append(try await self.id(node: node))
        }
        return results
    }

    /// Get all initial nodes.
    public func initialNodes(after cursor: StoreCursor?, limit: Int) async throws(StorageError) -> StorePage<
        Node
    > {
        let startIndex: Int
        if let cursor {
            startIndex = try cursor.asInt
            guard startIndex >= 0 else {
                throw StorageError.invalidInput(message: "Malformed cursor provided.")
            }
        } else {
            startIndex = 0
        }
        let endIndex = min(startIndex + limit, self.initialNodes.endIndex)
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
    public func isInitial(node: UUID) async throws(StorageError) -> Bool {
        self.initialNodes.contains(node)
    }

    /// Mark a node as an initial node in the store.
    public func makeInitial(node: UUID) async throws(StorageError) {
        guard !(try await self.isInitial(node: node)) else {
            return
        }
        self.initialNodes.append(node)
    }

    /// Mark multiple nodes as initial nodes in the store.
    public func makeInitial(nodes: [UUID]) async throws(StorageError) {
        let nodesSet = Set(nodes)
        let matchingNodes = self.initialNodes.filter { nodesSet.contains($0) }
        let newNodes = Array(nodesSet.subtracting(matchingNodes))
        self.initialNodes.append(contentsOf: newNodes)
    }

    /// Retrieve nodes by their UUIDs.
    public func nodes(ids: [UUID]) async throws(StorageError) -> [Node] {
        try ids.map { id throws(StorageError) -> Node in
            guard let node = self.nodes[id] else {
                throw StorageError.corruptedStore(message: "Missing node at ID \(id)")
            }
            return node
        }
    }

    /// Fetch all nodes after the given cursor, up to the specified limit.
    public func nodes(after cursor: StoreCursor?, limit: Int) async throws(StorageError) -> StorePage<Node> {
        let startIndex: Int
        if let cursor = cursor {
            startIndex = try cursor.asInt
            guard startIndex >= 0 else {
                throw StorageError.invalidInput(message: "Malformed cursor provided.")
            }
        } else {
            startIndex = 0
        }
        let endIndex = min(startIndex + limit, self.nodeOrder.endIndex)
        let ids = self.nodeOrder[startIndex..<endIndex]
        let nodes = try ids.map { id throws(StorageError) -> Node in
            guard let node = self.nodes[id] else {
                throw StorageError.corruptedStore(message: "Missing node at ID \(id)")
            }
            return node
        }
        let cursor = endIndex != self.nodeOrder.endIndex ? StoreCursor(index: endIndex) : nil
        return StorePage(items: nodes, nextCursor: cursor)
    }

    /// Reset the store by removing all nodes, edges, and initial nodes.
    public func reset() async throws(StorageError) {
        self.edges.removeAll()
        self.nodes.removeAll()
        self.nodeOrder.removeAll()
        self.ids.removeAll()
        self.initialNodes.removeAll()
    }

}

/// Add integer conversion helper for cursor.
extension StoreCursor {
    /// The cursor as an index.
    @inlinable var asInt: Int {
        get throws(StorageError) {
            try self.token.withUnsafeBytes { pointer throws(StorageError) -> Int in
                guard let index = pointer.assumingMemoryBound(to: Int.self).baseAddress?.pointee else {
                    throw StorageError.invalidInput(message: "malformed cursor.")
                }
                return index
            }
        }
    }

    /// Create a cursor from an index.
    init(index: Int) {
        var indexCopy = index
        self.init(token: withUnsafeBytes(of: &indexCopy) { Data($0) })
    }
}
