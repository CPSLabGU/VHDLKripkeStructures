import Foundation
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines

/// Decodes one GPU batch at a time, without retaining previously generated graph data.
struct StoreGPUOutput<Store: KripkeStructureStore> {
    /// The arrangement being composed.
    let arrangement: Arrangement
    /// Immutable component graph stores.
    let components: [LLFSMInstance: any KripkeStructureStore]
    /// Compact component UUID and index metadata.
    let input: StoreGPUInput
    /// The destination graph store.
    let output: Store

    /// Resolve batch-local component payloads and commit all nodes and edges atomically.
    func write(_ batch: StoreGPUBatch) async throws {
        try Task.checkCancellation()
        guard batch.sources.count == batch.counts.count else {
            throw StorageError.corruptedStore(message: "GPU source and count arrays do not match.")
        }
        let keys = Array(Set(batch.sources + batch.targets))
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
        var nodes: [UInt64: Node] = [:]
        for (key, ids) in zip(keys, identifiers) {
            let scoped = try self.input.instances.indices.map { index in
                guard let node = payloads[index][ids[index]] else {
                    throw StorageError.corruptedStore(message: "A GPU component payload is missing.")
                }
                return ScopedNode(instance: self.input.instances[index], node: node)
            }
            nodes[key] = Node(node: CombinedNode(scopedNodes: scoped), arrangement: self.arrangement)
        }
        var edges: [Node: Set<Edge>] = [:]
        var offset = 0
        for (source, count) in zip(batch.sources, batch.counts) {
            guard Int(count) <= batch.targets.count - offset, let node = nodes[source] else {
                throw StorageError.corruptedStore(message: "GPU adjacency counts exceed the target array.")
            }
            let lead = Int(source & self.input.masks[0])
            guard self.input.leadCosts.indices.contains(lead), let cost = self.input.leadCosts[lead] else {
                throw StorageError.corruptedStore(message: "GPU source cost is missing.")
            }
            let end = offset + Int(count)
            for key in batch.targets[offset..<end] {
                guard let target = nodes[key] else {
                    throw StorageError.corruptedStore(message: "GPU target payload is missing.")
                }
                edges[node, default: []].insert(Edge(target: target, cost: cost))
            }
            offset = end
        }
        guard offset == batch.targets.count else {
            throw StorageError.corruptedStore(message: "GPU batch has unassigned targets.")
        }
        let uniqueNodes = Array(Set(nodes.values))
        try Task.checkCancellation()
        _ = try await self.output.addNodesAndEdges(
            nodes: uniqueNodes,
            edges: uniqueNodes.map { Array(edges[$0] ?? []) }
        )
    }
}
