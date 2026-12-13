import VHDLKripkeStructures

/// Add transformation from a store.
extension KripkeStructure {

    /// Construct a Kripke structure from a storage representation.
    ///
    /// This operation loads the complete Kripke structure into memory.
    /// - Parameter store: The storage representation of the Kripke structure.
    /// - Parameter pageSize: The maximum number of items to fetch per page. Defaults to 1024.
    /// - Throws: An error if fetching from the store fails or `pageSize` is not positive.
    /// - Warning: This initialiser acts on the store through multiple fetches. As a result, other processes
    /// that have access to the store may corrupt the data being fetched. Please ensure you have exclusive
    /// access to the store before calling this initialiser.
    /// - SeeAlso: ``KripkeStructureStore``.
    @inlinable
    public convenience init<T>(store: T, pageSize: Int = 1024) async throws where T: KripkeStructureStore {
        guard pageSize > 0 else {
            throw StorageError.invalidInput(message: "Page size must be positive.")
        }
        var edgesCursor: StoreCursor?
        var edges: [Node: [Edge]] = [:]
        repeat {
            let page = try await store.edges(after: edgesCursor, limit: pageSize)
            for view in page.items {
                guard edges.updateValue(view.edges, forKey: view.node) == nil else {
                    throw StorageError.corruptedStore(message: "Duplicate edge source returned by store.")
                }
            }
            edgesCursor = page.nextCursor
        } while edgesCursor != nil
        var initialNodesCursor: StoreCursor?
        var initialNodes: Set<Node> = []
        repeat {
            let page = try await store.initialNodes(after: initialNodesCursor, limit: pageSize)
            initialNodes.formUnion(page.items.map(\.node))
            initialNodesCursor = page.nextCursor
        } while initialNodesCursor != nil
        var nodesCursor: StoreCursor?
        var nodes: [Node] = []
        repeat {
            let page = try await store.nodes(after: nodesCursor, limit: pageSize)
            nodes += page.items.map(\.node)
            nodesCursor = page.nextCursor
        } while nodesCursor != nil
        self.init(nodes: nodes, edges: edges, initialStates: initialNodes)
    }

}
