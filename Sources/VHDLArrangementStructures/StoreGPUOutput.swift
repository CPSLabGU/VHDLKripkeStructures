import Foundation
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines

/// One validated source adjacency list decoded from a GPU batch.
private struct StoreGPUAdjacency {
    /// Packed source node key.
    let source: UInt64
    /// Packed target node keys.
    let targets: ArraySlice<UInt64>
    /// The common transition cost.
    let cost: Cost
}

/// Component data loaded for one batch's packed keys.
private struct StoreGPUComponentCache {
    /// The builder used to reconstruct combined nodes.
    let builder: CombinedNodeBuilder
    /// Cached component parts indexed by instance and local node index.
    let parts: [[CombinedNodeBuilder.Part?]]
}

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
    /// Precomputed component parts by instance and packed local index, bounded by component graph sizes.
    private var componentParts: [[CombinedNodeBuilder.Part?]]
    /// Arrangement lookups computed on first use.
    private var builder: CombinedNodeBuilder?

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
        self.componentParts = input.nodeIDs.map { Array(repeating: nil, count: $0.count) }
    }

    /// Build the combined node for a packed key from cached component parts.
    private static func combine(
        _ key: UInt64,
        builder: CombinedNodeBuilder,
        cache: [[CombinedNodeBuilder.Part?]],
        input: StoreGPUInput,
        names: inout CombinedNodeBuilder.NameCache
    ) throws -> Node {
        let parts = try input.instances.indices.map { index in
            let local = Int((key >> UInt64(input.shifts[index])) & input.masks[index])
            guard let part = cache[index][local] else {
                throw StorageError.corruptedStore(message: "A GPU component payload is missing.")
            }
            return part
        }
        return try builder.build(parts, names: &names)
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
        let components = try await self.loadComponents(keys)
        let input = self.input
        return try await keys.orderedChunkMap { chunk in
            var names = CombinedNodeBuilder.NameCache()
            return try chunk.map {
                try Self.combine(
                    $0,
                    builder: components.builder,
                    cache: components.parts,
                    input: input,
                    names: &names
                )
            }
        }
    }

    /// Decode and precompute each component node at most once for the lifetime of the sink.
    private func loadComponents(_ keys: [UInt64]) async throws -> StoreGPUComponentCache {
        let builder =
            try self.builder
            ?? CombinedNodeBuilder(arrangement: self.arrangement, instances: self.input.instances)
        self.builder = builder
        for index in self.input.instances.indices {
            let shift = UInt64(self.input.shifts[index])
            let mask = self.input.masks[index]
            var missing: Set<Int> = []
            for key in keys {
                let local = Int((key >> shift) & mask)
                guard self.componentParts[index].indices.contains(local) else {
                    throw StorageError.corruptedStore(message: "GPU returned an invalid component index.")
                }
                if self.componentParts[index][local] == nil { missing.insert(local) }
            }
            guard !missing.isEmpty else { continue }
            guard let component = self.components[self.input.instances[index]] else {
                throw StorageError.invalidInput(message: "A component store is missing.")
            }
            let locals = Array(missing)
            let nodes = try await component.nodes(ids: locals.map { self.input.nodeIDs[index][$0] })
            guard nodes.count == locals.count else {
                throw StorageError.corruptedStore(message: "Incorrect GPU component payload count.")
            }
            for (local, node) in zip(locals, nodes) {
                self.componentParts[index][local] = try builder.part(node.node, instance: index)
            }
        }
        return StoreGPUComponentCache(builder: builder, parts: self.componentParts)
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
                return SQLiteBatchAdjacency(source: source, targets: targets, cost: list.cost)
            }
        let components = try await self.loadComponents(incoming)
        let input = self.input
        let nodes = try await incoming.orderedChunkMap { chunk in
            let encoder = SQLiteStore.makeEncoder()
            var names = CombinedNodeBuilder.NameCache()
            return try chunk.map { key in
                try SQLitePreparedNode(
                    node: Self.combine(
                        key,
                        builder: components.builder,
                        cache: components.parts,
                        input: input,
                        names: &names
                    ),
                    encoder: encoder
                )
            }
        }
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
    ) throws -> [StoreGPUAdjacency] {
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
                return StoreGPUAdjacency(source: source, targets: targets, cost: cost)
            }
        guard offset == batch.targets.count else {
            throw StorageError.corruptedStore(message: "GPU batch has unassigned targets.")
        }
        return lists
    }
}

/// Ordered parallel transformation of contiguous chunks.
extension Array where Element: Sendable {
    /// Transform contiguous chunks on all cores, preserving input order and propagating the first error.
    @inlinable
    func orderedChunkMap<Result: Sendable>(
        minimumChunk: Int = 64,
        _ transform: @escaping @Sendable (ArraySlice<Element>) throws -> [Result]
    ) async throws -> [Result] {
        let workers = Swift.min(
            self.count / Swift.max(1, minimumChunk),
            ProcessInfo.processInfo.activeProcessorCount
        )
        guard workers > 1 else { return try transform(self[...]) }
        let size = (self.count + workers - 1) / workers
        return try await withThrowingTaskGroup(of: (Int, [Result]).self) { group in
            for start in stride(from: 0, to: self.count, by: size) {
                let chunk = self[start..<Swift.min(start + size, self.count)]
                group.addTask { (start, try transform(chunk)) }
            }
            var parts: [(Int, [Result])] = []
            for try await part in group { parts.append(part) }
            return parts.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
    }
}
