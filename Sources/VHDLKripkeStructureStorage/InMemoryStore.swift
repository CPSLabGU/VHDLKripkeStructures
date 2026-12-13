import Foundation
import VHDLKripkeStructures

// swiftlint:disable type_body_length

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
    @usableFromInline var ids: [Node: UUID] = [:]

    /// The neighbours of each node.
    @usableFromInline var neighbours: [UUID: NodeLinkedList] = [:]

    /// The initial nodes.
    @usableFromInline var initialNodes: [UUID] = []

    /// The number of nodes in the store.
    @inlinable public var nodeCount: Int {
        get async throws(StorageError) {
            self.nodes.count
        }
    }

    /// The number of edges in the store.
    @inlinable public var edgeCount: Int {
        get async throws(StorageError) {
            self.edges.values.reduce(0) { $0 + $1.count }
        }
    }

    /// The number of initial nodes in the store.
    @inlinable public var initialNodeCount: Int {
        get async throws(StorageError) {
            self.initialNodes.count
        }
    }

    /// Construct an in-memory store.
    @inlinable
    public init() {}

    /// Construct an in-memory store from a versioned JSON Lines graph file.
    ///
    /// The file is decoded incrementally and retains its serialized node IDs.
    /// - Parameters:
    ///   - contentsOfJSONLines: URL of a JSON Lines file produced by
    /// ``KripkeStructureStore/writeJSONLines(to:encoder:pageSize:)``.
    ///   - decoder: Decoder used for each record.
    /// - Throws: An error if the URL cannot be read or the file is malformed or unsupported.
    public init(contentsOfJSONLines fileURL: URL, decoder: JSONDecoder = JSONDecoder()) async throws {
        try await KripkeStructureStoreJSONLinesImporter.load(from: fileURL, into: self, decoder: decoder)
    }

    /// Add edges to a node.
    @inlinable
    @discardableResult
    public func addEdges(node: UUID, edges: [Edge]) async throws(StorageError) -> [UUID] {
        guard self.nodes[node] != nil else {
            throw StorageError.invalidInput(message: "Adding edges to a node that doesn't exist.")
        }
        var ids: [UUID] = []
        var newIDs: Set<UUID> = []
        let firstNode = self.firstNode
        let lastNode = self.lastNode
        do {
            for edge in edges {
                if let id = self.ids[edge.target] {
                    ids.append(id)
                    continue
                }
                let newId = try self.performAddNode(node: edge.target)
                ids.append(newId)
                newIDs.insert(newId)
            }
        } catch {
            newIDs.forEach {
                if let node = self.nodes[$0] {
                    self.ids[node] = nil
                }
                self.nodes[$0] = nil
                self.neighbours[$0] = nil
            }
            self.firstNode = firstNode
            self.lastNode = lastNode
            if let lastNode = lastNode {
                self.neighbours[lastNode]?.next = nil
            }
            throw error
        }
        self.edges[node, default: []].formUnion(edges)
        return ids
    }

    // swiftlint:disable function_body_length

    /// Add edges to miltiple nodes.
    @inlinable
    @discardableResult
    public func addEdges(nodes: [UUID], edges: [[Edge]]) async throws(StorageError) -> [[UUID]] {
        let nodesSet = Set(nodes)
        guard nodesSet.count == nodes.count, nodes.count == edges.count else {
            throw StorageError.invalidInput(
                message: "Nodes must be unique. The number of nodes must match the number of edges arrays."
            )
        }
        guard !nodes.isEmpty else {
            return []
        }
        guard nodesSet.isSubset(of: self.nodes.keys) else {
            let invalidNodes = nodes.filter { self.nodes[$0] == nil }
            throw StorageError.invalidInput(
                message:
                    "The following nodes do not exist in storage:"
                    + "\n\(invalidNodes.map(\.uuidString).joined(separator: "\n"))"
            )
        }
        var ids: [[UUID]] = []
        var newIDs: Set<UUID> = []
        let firstNode = self.firstNode
        let lastNode = self.lastNode
        do {
            for edgeArray in edges {
                var idSubArray: [UUID] = []
                for edge in edgeArray {
                    if let id = self.ids[edge.target] {
                        idSubArray.append(id)
                        continue
                    }
                    let newId = try self.performAddNode(node: edge.target)
                    idSubArray.append(newId)
                    newIDs.insert(newId)
                }
                ids.append(idSubArray)
            }
        } catch {
            newIDs.forEach {
                if let node = self.nodes[$0] {
                    self.ids[node] = nil
                }
                self.nodes[$0] = nil
                self.neighbours[$0] = nil
            }
            self.firstNode = firstNode
            self.lastNode = lastNode
            if let lastNode = lastNode {
                self.neighbours[lastNode]?.next = nil
            }
            throw error
        }
        let dictionary = Dictionary(uniqueKeysWithValues: zip(nodes, edges.map { Set($0) }))
        self.edges.merge(dictionary) { $0.union($1) }
        return ids
    }

    // swiftlint:enable function_body_length

    /// Add or get a node to the storage.
    @inlinable
    @discardableResult
    public func addNode(node: Node) async throws(StorageError) -> UUID {
        try self.performGetOrAddNode(node: node)
    }

    /// Add a node using a stable identifier while importing a serialized graph.
    @inlinable
    public func addNode(node: Node, withID id: UUID) async throws(StorageError) {
        _ = try self.performAddNode(node: node, withID: id)
    }

    /// Add or get multiple nodes to the storage.
    @inlinable
    @discardableResult
    public func addNodes(nodes: [Node]) async throws(StorageError) -> [UUID] {
        var ids: [UUID] = []
        var newIDs: [UUID] = []
        let firstNode = self.firstNode
        let lastNode = self.lastNode
        do {
            for node in nodes {
                if let id = self.ids[node] {
                    ids.append(id)
                    continue
                }
                let id = try self.performAddNode(node: node)
                ids.append(id)
                newIDs.append(id)
            }
        } catch {
            let newNodes = newIDs.compactMap { self.nodes[$0] }
            newIDs.forEach {
                self.nodes[$0] = nil
                self.neighbours[$0] = nil
            }
            newNodes.forEach { self.ids[$0] = nil }
            self.firstNode = firstNode
            self.lastNode = lastNode
            if let lastNode {
                self.neighbours[lastNode]?.next = nil
            }
            throw error
        }
        return ids
    }

    // swiftlint:disable function_body_length

    /// Add multiple nodes with their corresponding edges to the storage.
    @inlinable
    @discardableResult
    public func addNodesAndEdges(nodes: [Node], edges: [[Edge]]) async throws(StorageError) -> [UUID] {
        let nodeSet = Set(nodes)
        guard nodeSet.count == nodes.count else {
            throw StorageError.invalidInput(
                message: "Duplicate nodes are not allowed."
            )
        }
        guard nodes.count == edges.count else {
            throw StorageError.invalidInput(
                message: "The number of nodes must match the number of edges arrays."
            )
        }
        guard !nodes.isEmpty else {
            return []
        }
        var ids: [UUID] = []
        var newIDs: [UUID] = []
        let firstNode = self.firstNode
        let lastNode = self.lastNode
        var newEdges: [UUID: Set<Edge>] = [:]
        do {
            for (node, edgeArray) in zip(nodes, edges) {
                let id: UUID
                if let currentId = self.ids[node] {
                    ids.append(currentId)
                    id = currentId
                } else {
                    let newID = try self.performAddNode(node: node)
                    id = newID
                    ids.append(newID)
                    newIDs.append(newID)
                }
                let currentEdges = self.edges[id] ?? []
                let uniqueEdges = Set(edgeArray.filter { !currentEdges.contains($0) })
                newEdges[id] = uniqueEdges
                self.edges[id, default: []].formUnion(uniqueEdges)
            }
        } catch {
            newEdges.forEach {
                self.edges[$0.key]?.subtract($0.value)
            }
            let nodes = newIDs.compactMap { self.nodes[$0] }
            nodes.forEach { self.ids[$0] = nil }
            newIDs.forEach {
                self.nodes[$0] = nil
                self.edges[$0] = nil
                self.neighbours[$0] = nil
            }
            self.firstNode = firstNode
            self.lastNode = lastNode
            if let lastNode {
                self.neighbours[lastNode]?.next = nil
            }
            throw error
        }
        return ids
    }

    /// Retrieve the number of edges for a given node.
    @inlinable
    public func edgeCount(node: UUID) async throws(StorageError) -> Int {
        self.edges[node]?.count ?? 0
    }

    /// Retrieve the number of edges for the given nodes.
    @inlinable
    public func edgeCount(nodes: [UUID]) async throws(StorageError) -> [Int] {
        nodes.map { self.edges[$0]?.count ?? 0 }
    }

    // swiftlint:enable function_body_length

    /// Get all edges for a node.
    @inlinable
    public func edges(node: UUID) async throws(StorageError) -> [Edge] {
        Array(self.edges[node] ?? [])
    }

    /// Get all edges for multiple nodes.
    @inlinable
    public func edges(nodes: [UUID]) async throws(StorageError) -> [[Edge]] {
        nodes.map { Array(self.edges[$0] ?? []) }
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
            guard let nodeObj = self.nodes[unwrappedNode], let linkedList = self.neighbours[unwrappedNode]
            else {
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
        self.ids[node] != nil
    }

    /// Get the ID for a given node if it exists in the store.
    @inlinable
    public func id(node: Node) async throws(StorageError) -> UUID? {
        self.ids[node]
    }

    /// Get the IDs for multiple nodes if they exist in the store.
    @inlinable
    public func ids(nodes: [Node]) async throws(StorageError) -> [UUID?] {
        nodes.map { self.ids[$0] }
    }

    /// Get all initial nodes.
    @inlinable
    public func initialNodes(after cursor: StoreCursor?, limit: Int) async throws(StorageError) -> StorePage<
        NodeView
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
            .map { node throws(StorageError) -> NodeView in
                guard let nodeObj = self.nodes[node] else {
                    throw StorageError.corruptedStore(message: "Missing node at ID \(node)")
                }
                return NodeView(id: node, node: nodeObj)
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

    /// Load an entire structure into the store.
    @inlinable
    public func load(structure: KripkeStructure) async throws(StorageError) {
        var newIDs: [UUID] = []
        let firstNode = self.firstNode
        let lastNode = self.lastNode
        var initialNodes: Set<UUID> = []
        var newEdges: [UUID: Set<Edge>] = [:]
        do throws(StorageError) {
            for node in structure.nodes {
                if let id = self.ids[node] {
                    if structure.initialStates.contains(node) {
                        initialNodes.insert(id)
                    }
                    continue
                }
                let id = try self.performAddNode(node: node)
                newIDs.append(id)
                if structure.initialStates.contains(node) {
                    initialNodes.insert(id)
                }
            }
            for (node, edges) in structure.edges {
                guard let id = self.ids[node] else {
                    throw StorageError.invalidInput(message: "Kripke structure has malformed data!")
                }
                let currentEdges = self.edges[id] ?? []
                let filteredEdges = Set(edges).subtracting(currentEdges)
                newEdges[id] = filteredEdges
                self.edges[id, default: []].formUnion(filteredEdges)
            }
        } catch {
            newEdges.forEach {
                self.edges[$0.key]?.subtract($0.value)
            }
            newIDs.forEach {
                if let node = self.nodes[$0] {
                    self.ids[node] = nil
                }
                self.nodes[$0] = nil
                self.neighbours[$0] = nil
            }
            self.firstNode = firstNode
            self.lastNode = lastNode
            if let lastNode {
                self.neighbours[lastNode]?.next = nil
            }
            throw error
        }
        let newInitialNodes = initialNodes.subtracting(self.initialNodes)
        self.initialNodes.append(contentsOf: newInitialNodes)
    }

    /// Mark a node as an initial node in the store.
    @inlinable
    public func makeInitial(node: UUID) async throws(StorageError) {
        guard self.nodes[node] != nil else {
            throw StorageError.invalidInput(message: "Node with ID \(node) does not exist.")
        }
        guard !self.initialNodes.contains(node) else {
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

    /// Retrieve a node by its UUID.
    @inlinable
    public func node(id: UUID) async throws(StorageError) -> Node {
        guard let node = self.nodes[id] else {
            throw StorageError.invalidInput(message: "Node does not exist in storage.")
        }
        return node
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
    public func nodes(after cursor: StoreCursor?, limit: Int) async throws(StorageError) -> StorePage<
        NodeView
    > {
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
        var nodes: [NodeView] = []
        var processedItems = 0
        repeat {
            guard let id = nextId else {
                break
            }
            guard let node = self.nodes[id], let linkedList = self.neighbours[id] else {
                throw StorageError.corruptedStore(message: "Missing node at ID \(id)")
            }
            nodes.append(NodeView(id: id, node: node))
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
        self.neighbours.removeAll()
    }

    /// Synchronous implementation of adding nodes.
    @inlinable
    func performGetOrAddNode(node: Node) throws(StorageError) -> UUID {
        guard let id = self.ids[node] else {
            return try self.performAddNode(node: node)
        }
        return id
    }

    /// Synchronous implementation of adding nodes.
    @inlinable
    func performAddNode(node: Node) throws(StorageError) -> UUID {
        let previousNode = self.lastNode
        let previousLinks: NodeLinkedList?
        if let previousNode {
            guard self.nodes[previousNode] != nil,
                let links = self.neighbours[previousNode], links.next == nil
            else {
                throw StorageError.corruptedStore(message: "Last node does not exist in storage.")
            }
            previousLinks = links
        } else {
            guard self.firstNode == nil, self.nodes.isEmpty, self.ids.isEmpty, self.neighbours.isEmpty else {
                throw StorageError.corruptedStore(message: "Store node links are inconsistent.")
            }
            previousLinks = nil
        }
        let id = UUID()
        if let previousNode, let previousLinks {
            self.neighbours[previousNode] = NodeLinkedList(previous: previousLinks.previous, next: id)
        } else {
            self.firstNode = id
        }
        self.lastNode = id
        let nodeLinkedList = NodeLinkedList(previous: previousNode, next: nil)
        self.nodes[id] = node
        self.ids[node] = id
        self.neighbours[id] = nodeLinkedList
        return id
    }

    /// Insert a node using a stable identifier from a serialized graph.
    @usableFromInline
    func performAddNode(node: Node, withID id: UUID) throws(StorageError) -> UUID {
        guard self.nodes[id] == nil else {
            throw StorageError.invalidInput(message: "Node ID already exists in storage.")
        }
        guard self.ids[node] == nil else {
            throw StorageError.invalidInput(message: "Node already exists in storage.")
        }
        let previousNode = self.lastNode
        let previousLinks: NodeLinkedList?
        if let previousNode {
            guard self.nodes[previousNode] != nil,
                let links = self.neighbours[previousNode], links.next == nil
            else {
                throw StorageError.corruptedStore(message: "Last node does not exist in storage.")
            }
            previousLinks = links
        } else {
            guard self.firstNode == nil, self.nodes.isEmpty, self.ids.isEmpty, self.neighbours.isEmpty else {
                throw StorageError.corruptedStore(message: "Store node links are inconsistent.")
            }
            previousLinks = nil
        }
        if let previousNode, let previousLinks {
            self.neighbours[previousNode] = NodeLinkedList(
                previous: previousLinks.previous,
                next: id
            )
        } else {
            self.firstNode = id
        }
        self.lastNode = id
        self.nodes[id] = node
        self.ids[node] = id
        self.neighbours[id] = NodeLinkedList(previous: previousNode, next: nil)
        return id
    }

}

// swiftlint:enable type_body_length

/// Add integer conversion helper for cursor.
extension StoreCursor {
    /// The cursor as a uuid.
    @inlinable var asUUID: UUID {
        get throws(StorageError) {
            guard self.token.count == MemoryLayout<uuid_t>.size else {
                throw StorageError.invalidInput(message: "Malformed cursor.")
            }
            return self.token.withUnsafeBytes {
                let uuid = $0.loadUnaligned(as: uuid_t.self)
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
            return self.token.withUnsafeBytes {
                $0.loadUnaligned(as: Int.self)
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

    /// The previous node's UUID, if any.
    @usableFromInline var previous: UUID?

    /// The next node's UUID, if any.
    @usableFromInline var next: UUID?

    /// Initialize a linked list node with the given current, previous, and next UUIDs.
    @inlinable
    init(previous: UUID?, next: UUID?) {
        self.previous = previous
        self.next = next
    }
    // swiftlint:disable:next file_length
}
