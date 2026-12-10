import Foundation
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines

/// Decodes one GPU batch at a time, retaining only stored identities between SQLite writes.
actor StoreGPUOutput<Store: KripkeStructureStore> {
    /// The arrangement being composed.
    let arrangement: Arrangement
    /// Immutable component graph stores.
    let components: [LLFSMInstance: any KripkeStructureStore]
    /// Compact component UUID and index metadata.
    let input: StoreGPUInput
    /// The destination graph store.
    let output: Store
    /// Packed keys already written successfully to SQLite.
    private var storedIDs: [UInt64: UUID] = [:]

    /// Create a sink for the serial stream of GPU batches.
    init(
        arrangement: Arrangement,
        components: [LLFSMInstance: any KripkeStructureStore],
        input: StoreGPUInput,
        output: Store
    ) {
        self.arrangement = arrangement
        self.components = components
        self.input = input
        self.output = output
    }

    /// Resolve batch-local component payloads and commit all nodes and edges atomically.
    func write(_ batch: StoreGPUBatch) async throws {
        try Task.checkCancellation()
        guard batch.sources.count == batch.counts.count else {
            throw StorageError.corruptedStore(message: "GPU source and count arrays do not match.")
        }
        let keys = Array(Set(batch.sources + batch.targets))
        if let sqlite = self.output as? SQLiteStore {
            try await self.writeIndexed(batch, keys: keys, to: sqlite)
            return
        }
        let nodes = Dictionary(uniqueKeysWithValues: zip(keys, try await self.materialize(keys)))
        try await self.writeGraph(batch, nodes: nodes)
    }

    /// Decode combined node payloads for the supplied keys in order.
    private func materialize(_ keys: [UInt64]) async throws -> [Node] {
        guard !keys.isEmpty else { return [] }
        let identifiers = try keys.map { try self.input.ids(key: $0) }
        var payloads: [[UUID: Node]] = []
        for index in self.input.instances.indices {
            guard let component = self.components[self.input.instances[index]] else {
                throw StorageError.invalidInput(message: "A component store is missing.")
            }
            let ids = Array(Set(identifiers.map { $0[index] }))
            let nodes = try await component.nodes(ids: ids)
            guard nodes.count == ids.count else {
                throw StorageError.corruptedStore(message: "Incorrect GPU component payload count.")
            }
            payloads.append(Dictionary(uniqueKeysWithValues: zip(ids, nodes)))
        }
        return try identifiers.map { ids in
            let scoped = try self.input.instances.indices.map { index in
                guard let node = payloads[index][ids[index]] else {
                    throw StorageError.corruptedStore(message: "A GPU component payload is missing.")
                }
                return ScopedNode(instance: self.input.instances[index], node: node)
            }
            return Node(node: CombinedNode(scopedNodes: scoped), arrangement: self.arrangement)
        }
    }

    /// Materialize only previously unseen keys and store edges without constructing Edge objects.
    private func writeIndexed(_ batch: StoreGPUBatch, keys: [UInt64], to sqlite: SQLiteStore) async throws {
        let incoming = keys.filter { self.storedIDs[$0] == nil }
        var endpoints: [UInt64: SQLiteBatchEndpoint] = [:]
        for key in keys {
            if let id = self.storedIDs[key] { endpoints[key] = .stored(id) }
        }
        for (index, key) in incoming.enumerated() { endpoints[key] = .incoming(index) }
        let adjacency = try self.adjacency(batch)
            .map { list in
                guard let source = endpoints[list.source] else {
                    throw StorageError.corruptedStore(message: "A GPU source endpoint is missing.")
                }
                let targets = try list.targets.map { key in
                    guard let target = endpoints[key] else {
                        throw StorageError.corruptedStore(message: "A GPU target endpoint is missing.")
                    }
                    return target
                }
                return (source: source, targets: targets, cost: list.cost)
            }
        let nodes = try await self.materialize(incoming)
        try Task.checkCancellation()
        let ids = try await sqlite.addIndexedBatch(nodes: nodes, adjacency: adjacency)
        for (key, id) in zip(incoming, ids) { self.storedIDs[key] = id }
    }

    /// Keep the value-based batch path for stores without indexed SQLite insertion.
    private func writeGraph(_ batch: StoreGPUBatch, nodes: [UInt64: Node]) async throws {
        var edges: [Node: Set<Edge>] = [:]
        for list in try self.adjacency(batch) {
            guard let source = nodes[list.source] else {
                throw StorageError.corruptedStore(message: "A GPU source payload is missing.")
            }
            for key in list.targets {
                guard let target = nodes[key] else {
                    throw StorageError.corruptedStore(message: "A GPU target payload is missing.")
                }
                edges[source, default: []].insert(Edge(target: target, cost: list.cost))
            }
        }
        let uniqueNodes = Array(Set(nodes.values))
        try Task.checkCancellation()
        _ = try await self.output.addNodesAndEdges(
            nodes: uniqueNodes,
            edges: uniqueNodes.map { Array(edges[$0] ?? []) }
        )
    }

    /// Validate the packed batch and recover each source's cost and target range.
    private func adjacency(
        _ batch: StoreGPUBatch
    ) throws -> [(source: UInt64, targets: ArraySlice<UInt64>, cost: Cost)] {
        var offset = 0
        let lists = try zip(batch.sources, batch.counts)
            .map { source, count in
                guard Int(count) <= batch.targets.count - offset else {
                    throw StorageError.corruptedStore(
                        message: "GPU adjacency counts exceed the target array."
                    )
                }
                guard let mask = self.input.masks.first else {
                    throw StorageError.corruptedStore(message: "GPU source mask is missing.")
                }
                let lead = Int(source & mask)
                guard self.input.leadCosts.indices.contains(lead), let cost = self.input.leadCosts[lead]
                else {
                    throw StorageError.corruptedStore(message: "GPU source cost is missing.")
                }
                let end = offset + Int(count)
                let targets = batch.targets[offset..<end]
                offset = end
                return (source: source, targets: targets, cost: cost)
            }
        guard offset == batch.targets.count else {
            throw StorageError.corruptedStore(message: "GPU batch has unassigned targets.")
        }
        return lists
    }
}
