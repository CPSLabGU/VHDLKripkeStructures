import Foundation
import VHDLKripkeStructures

/// A protocol defining the interfance for types defining Kripke structure storage.
public protocol KripkeStructureStore: Sendable {

    /// The number of nodes in the store.
    var nodeCount: Int { get async throws }

    /// The number of edges in the store.
    var edgeCount: Int { get async throws }

    /// The number of initial nodes in the store.
    var initialNodeCount: Int { get async throws }

    /// The minimum energy labelling an edge in this kripke structure.
    /// - Throws: `StorageError.invalidInput` if the store has no edges.
    var minimumEnergy: ScientificQuantity { get async throws }

    /// The minimum time labelling an edge in this kripke structure.
    /// - Throws: `StorageError.invalidInput` if the store has no edges.
    var minimumTime: ScientificQuantity { get async throws }

    /// Add edges to a node.
    ///
    /// Add the given ``edges`` to the specified ``node``. This operation appends to any existing node the
    /// new edges contained within the ``edges`` parameter. Any edge that already exists is not added to the
    /// store. This method also adds new nodes to the store if they are a target of an edge and they don't
    /// currently exist.
    /// - Parameters:
    ///   - node: The UUID of the node to add edges to.
    ///   - edges: The edges to add to the node.
    /// - Returns: One target UUID per input edge, in input order, including duplicate or existing edges.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Edge``.
    @discardableResult
    func addEdges(node: UUID, edges: [Edge]) async throws -> [NodeView]

    /// Add edges to multiple nodes.
    ///
    /// Add the given ``edges`` to the specified ``nodes``. This operation appends to any existing nodes the
    /// new edges contained within the ``edges`` parameter. Any edge that already exists is not added to the
    /// store. This method also adds new nodes to the store if they are a target of an edge and they don't
    /// currently exist.
    /// - Parameters:
    ///   - nodes: The UUIDs of the nodes to add edges to.
    ///   - edges: The edges to add to the nodes.
    /// - Returns: Target UUIDs grouped in source order, with one UUID per input edge in edge order,
    /// including duplicate or existing edges.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Edge``.
    @discardableResult
    func addEdges(nodes: [UUID], edges: [[Edge]]) async throws -> [[NodeView]]

    /// Add a single node to the store if it doesn't exist.
    ///
    /// - Parameter node: The node to add.
    /// - Returns: The UUID of the added or existing node.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``.
    @discardableResult
    func addNode(node: Node) async throws -> UUID

    /// Add a node with a stable caller-supplied identifier, for importing serialized graphs.
    ///
    /// Implementations must reject an ID that is already in use and a node value already present in the
    /// store.
    /// - Parameters:
    ///   - node: The node to add.
    ///   - id: The stable identifier to associate with the node.
    /// - Throws: An error if the ID or node already exists, or if storage fails.
    /// - SeeAlso: ``Node``.
    func addNode(node: Node, withID id: UUID) async throws

    /// Add multiple nodes to the store if they don't exist.
    ///
    /// - Parameter nodes: The nodes to add.
    /// - Returns: The UUIDs of the added or existing nodes.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``.
    @discardableResult
    func addNodes(nodes: [Node]) async throws -> [NodeView]

    /// Add multiple nodes and their corresponding edges to the store.
    ///
    /// - Parameters:
    ///   - nodes: The nodes to add.
    ///   - edges: The edges to add for each node.
    /// - Returns: The UUIDs of the added or existing nodes.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``, ``Edge``.
    @discardableResult
    func addNodesAndEdges(nodes: [Node], edges: [[Edge]]) async throws -> [NodeView]

    /// Retrieve the number of edges for a given node.
    ///
    /// - Parameter node: The UUID of the node to retrieve the edge count for.
    /// - Returns: The number of edges for the specified node.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Edge``.
    func edgeCount(node: UUID) async throws -> Int

    /// Retrieve the number of edges for the given nodes.
    ///
    /// - Parameter nodes: The UUIDs of the nodes to retrieve the edge count for.
    /// - Returns: One edge count per input node, in input order.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Edge``.
    func edgeCount(nodes: [UUID]) async throws -> [Int]

    /// Retrieve all edges for a given node.
    ///
    /// - Parameter node: The UUID of the node to retrieve edges for.
    /// - Returns: The edges for the specified node.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Edge``.
    func edges(node: UUID) async throws -> EdgePage

    /// Retrieve all edges for the given nodes.
    ///
    /// - Parameter nodes: The UUIDs of the nodes to retrieve edges for.
    /// - Returns: The edges for the specified nodes.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Edge``.
    func edges(nodes: [UUID]) async throws -> [EdgePage]

    /// Read source edge lists, continuing after `cursor` when provided.
    ///
    /// The order of returned edge lists and each list's edges is unspecified. `limit` is the maximum number
    /// of source edge lists, and each returned view contains the source's complete edge list. Callers must
    /// use a cursor only with the store and query that produced it; implementations reject malformed or
    /// out-of-range cursors and non-positive limits.
    /// - Parameters:
    ///   - cursor: The cursor to continue from, or `nil` to start from the beginning.
    ///   - limit: The maximum number of edges to retrieve.
    /// - Returns: A page of edges after the specified cursor.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``EdgeView``, ``StoreCursor``, ``StorePage``.
    func edges(after cursor: StoreCursor?, limit: Int) async throws -> StorePage<EdgePage>

    /// Check if a node exists in the store.
    ///
    /// - Parameter node: The node to check for existence.
    /// - Returns: `true` if the node exists, `false` otherwise.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``.
    func exists(node: Node) async throws -> Bool

    /// Retrieve the UUID of a given node if it exists.
    ///
    /// - Parameter node: The node to retrieve the UUID for.
    /// - Returns: The UUID of the node if it exists, `nil` otherwise.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``.
    func id(node: Node) async throws -> UUID?

    /// Retrieve the UUIDs of the given nodes.
    ///
    /// - Parameter nodes: The nodes to retrieve UUIDs for.
    /// - Returns: The UUIDs of the nodes, with `nil` for nodes that do not exist.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``.
    func ids(nodes: [Node]) async throws -> [UUID?]

    /// Read initial nodes, continuing after `cursor` when provided.
    ///
    /// Callers must use a cursor only with the store and query that produced it; implementations reject
    /// malformed or out-of-range cursors and non-positive limits.
    /// - Parameters:
    ///   - cursor: The cursor to continue from, or `nil` to start from the beginning.
    ///   - limit: The maximum number of initial nodes to retrieve.
    /// - Returns: A page of initial nodes after the specified cursor.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``, ``StoreCursor``, ``StorePage``.
    func initialNodes(after cursor: StoreCursor?, limit: Int) async throws -> StorePage<NodeView>

    /// Check if a node is marked as an initial node in the store.
    ///
    /// - Parameter node: The UUID of the node to check.
    /// - Returns: `true` if the node is initial, `false` otherwise.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``.
    func isInitial(node: UUID) async throws -> Bool

    /// Load an entire Kripke structure into the store.
    ///
    /// - Parameter structure: The Kripke structure to load.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``KripkeStructure``.
    func load(structure: KripkeStructure) async throws

    /// Mark a node as an initial node in the store.
    ///
    /// - Parameter node: The UUID of the node to mark as initial.
    /// - Throws: An error if the operation fails.
    func makeInitial(node: UUID) async throws

    /// Mark multiple nodes as initial nodes in the store.
    ///
    /// - Parameter nodes: The UUIDs of the nodes to mark as initial.
    /// - Throws: An error if the operation fails.
    func makeInitial(nodes: [UUID]) async throws

    /// Retrieve a node by its UUID.
    ///
    /// - Parameter id: The UUID of the node to retrieve.
    /// - Returns: The node corresponding to the given UUID.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``.
    func node(id: UUID) async throws -> NodeView

    /// Retrieve nodes by their UUIDs.
    ///
    /// - Parameter ids: The UUIDs of the nodes to retrieve.
    /// - Returns: The nodes corresponding to the given UUIDs.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``.
    func nodes(ids: [UUID]) async throws -> [NodeView]

    /// Read nodes, continuing after `cursor` when provided.
    ///
    /// Callers must use a cursor only with the store and query that produced it; implementations reject
    /// malformed or out-of-range cursors and non-positive limits.
    /// - Parameters:
    ///   - cursor: The cursor to continue from, or `nil` to start from the beginning.
    ///   - limit: The maximum number of nodes to retrieve.
    /// - Returns: A page of nodes after the specified cursor.
    /// - Throws: An error if the operation fails.
    /// - SeeAlso: ``Node``, ``StoreCursor``, ``StorePage``.
    func nodes(after cursor: StoreCursor?, limit: Int) async throws -> StorePage<NodeView>

    /// Reset the store, clearing all nodes and edges.
    ///
    /// - Throws: An error if the operation fails.
    func reset() async throws

}
