import Foundation
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines
import VHDLParsing

/// A bounded set of complete GPU adjacency lists expressed as packed keys.
struct StoreGPUBatch: Sendable {
    /// Source keys in adjacency-list order.
    let sources: [UInt64]
    /// Number of targets per source.
    let counts: [UInt32]
    /// Target keys grouped by source.
    let targets: [UInt64]
    /// Discovered but not yet expanded combined nodes after this batch.
    let pendingCount: Int
    /// Combined nodes expanded through this batch.
    let processedCount: Int

    /// Create a batch with optional traversal counters for test fixtures and legacy adapters.
    init(
        sources: [UInt64],
        counts: [UInt32],
        targets: [UInt64],
        pendingCount: Int = 0,
        processedCount: Int = 0
    ) {
        self.sources = sources
        self.counts = counts
        self.targets = targets
        self.pendingCount = pendingCount
        self.processedCount = processedCount
    }
}

/// Compact GPU input built from store pages without retaining component node payloads.
struct StoreGPUInput: Sendable {
    /// Component instances in packed-key order.
    let instances: [LLFSMInstance]
    /// Component UUIDs indexed by their packed local index.
    var nodeIDs: [[UUID]] = []
    /// Packed local indices keyed by component UUID.
    var indices: [[UUID: UInt32]] = []
    /// Bit positions of local node indices.
    var shifts: [UInt32] = []
    /// Bit masks of local node indices.
    var masks: [UInt64] = []
    /// Base node offset for each instance.
    var nodeBase: [UInt32] = []
    /// Starting transition offset per node.
    var edgeStarts: [UInt32] = []
    /// Outgoing transition count per node.
    var edgeCounts: [UInt32] = []
    /// Packed local target index per transition.
    var edgeTargets: [UInt32] = []
    /// Whether each transition satisfies local static constraints.
    var edgeStatic: [UInt8] = []
    /// Starting global constraint offset per transition.
    var constraintStarts: [UInt32] = []
    /// Global constraint count per transition.
    var constraintCounts: [UInt32] = []
    /// Global index per constraint.
    var constraintGlobals: [Int32] = []
    /// Value index per constraint.
    var constraintValues: [Int32] = []
    /// Global contribution kind per node and global variable.
    var contributionKinds: [UInt8] = []
    /// Global contribution value per node and global variable.
    var contributionValues: [Int32] = []
    /// Source transition cost for nodes of the leading instance.
    var leadCosts: [Cost?] = []
    /// Maximum outgoing degree of a component node.
    var maxEdges = 1
    /// Number of global variables used by the shader.
    var globalCount = 0

    /// Prepare shader tables from stable component stores; return nil for unsupported key geometry.
    static func prepare(
        arrangement: Arrangement,
        components: [LLFSMInstance: any KripkeStructureStore]
    ) async throws -> Self? {
        let instances = arrangement.allInstances.sorted { $0.name < $1.name }
        let globals = arrangement.globalVariables.sorted()
        guard !instances.isEmpty, instances.count <= 64, globals.count <= 64 else { return nil }
        var result = Self(instances: instances)
        result.globalCount = globals.count
        var totalBits = 0
        for instance in instances {
            guard let store = components[instance] else {
                throw StorageError.invalidInput(message: "A component store is missing.")
            }
            var ids: [UUID] = []
            var indices: [UUID: UInt32] = [:]
            var cursor: StoreCursor?
            repeat {
                try Task.checkCancellation()
                let page = try await store.nodes(after: cursor, limit: 1024)
                let identifiers = try await store.ids(nodes: page.items)
                guard identifiers.count == page.items.count else {
                    throw StorageError.corruptedStore(message: "Incorrect component ID count.")
                }
                for id in identifiers {
                    guard let id, indices[id] == nil, ids.count < Int(UInt32.max) else {
                        throw StorageError.corruptedStore(
                            message: "Missing, repeated, or excessive component IDs."
                        )
                    }
                    indices[id] = UInt32(ids.count)
                    ids.append(id)
                }
                cursor = page.nextCursor
            } while cursor != nil
            guard !ids.isEmpty else { return nil }
            let bits = max(1, UInt64.bitWidth - UInt64(ids.count - 1).leadingZeroBitCount)
            guard totalBits + bits <= UInt64.bitWidth else { return nil }
            result.shifts.append(UInt32(totalBits))
            result.masks.append(bits == UInt64.bitWidth ? .max : (1 << UInt64(bits)) - 1)
            totalBits += bits
            result.nodeIDs.append(ids)
            result.indices.append(indices)
        }
        var values: [SignalLiteral: Int32] = [:]
        for (index, instance) in instances.enumerated() {
            guard let store = components[instance] else {
                throw StorageError.invalidInput(message: "A component store is missing.")
            }
            let base = result.edgeStarts.count
            guard base <= Int(UInt32.max) else { return nil }
            result.nodeBase.append(UInt32(base))
            let count = result.nodeIDs[index].count
            result.edgeStarts.append(contentsOf: repeatElement(0, count: count))
            result.edgeCounts.append(contentsOf: repeatElement(0, count: count))
            result.contributionKinds.append(contentsOf: repeatElement(0, count: count * globals.count))
            result.contributionValues.append(contentsOf: repeatElement(-1, count: count * globals.count))
            if index == 0 { result.leadCosts = Array(repeating: nil, count: count) }
            var start = 0
            while start < count {
                try Task.checkCancellation()
                let end = start + min(32, count - start)
                let ids = Array(result.nodeIDs[index][start..<end])
                let nodes = try await store.nodes(ids: ids)
                let edges = try await store.edges(nodes: ids)
                guard nodes.count == ids.count, edges.count == ids.count else {
                    throw StorageError.corruptedStore(message: "Incorrect component page size.")
                }
                for offset in nodes.indices {
                    let targets = try await store.ids(nodes: edges[offset].map(\.target))
                    guard targets.count == edges[offset].count else {
                        throw StorageError.corruptedStore(message: "Incorrect component target ID count.")
                    }
                    try result.encode(
                        node: nodes[offset],
                        edges: edges[offset],
                        targets: targets,
                        instance: instance,
                        instanceIndex: index,
                        localIndex: start + offset,
                        arrangement: arrangement,
                        globals: globals,
                        values: &values
                    )
                }
                start = end
            }
        }
        return result
    }

    /// Encode one component source's transitions and global contributions.
    private mutating func encode(
        node: Node,
        edges: [Edge],
        targets: [UUID?],
        instance: LLFSMInstance,
        instanceIndex: Int,
        localIndex: Int,
        arrangement: Arrangement,
        globals: [ArrangementVariableName],
        values: inout [SignalLiteral: Int32]
    ) throws {
        guard edges.count <= Int(UInt32.max), self.edgeTargets.count <= Int(UInt32.max) - edges.count else {
            throw StorageError.invalidInput(message: "Component GPU edge capacity exceeded.")
        }
        if let first = edges.first, !edges.allSatisfy({ $0.cost == first.cost }) {
            throw StorageError.invalidInput(message: "Component edges have inconsistent costs.")
        }
        let source = Int(self.nodeBase[instanceIndex]) + localIndex
        self.edgeStarts[source] = UInt32(self.edgeTargets.count)
        self.edgeCounts[source] = UInt32(edges.count)
        self.maxEdges = max(self.maxEdges, edges.count)
        if instanceIndex == 0 { self.leadCosts[localIndex] = edges.first?.cost }
        let externals = arrangement.externals(instance: instance)
        let mapping = arrangement.externalMappings[instance.name] ?? [:]
        let reverse = arrangement.reverseExternalMappings[instance.name]
        for (edge, id) in zip(edges, targets) {
            guard let id, let targetID = self.indices[instanceIndex][id] else {
                throw StorageError.corruptedStore(message: "Component edge target is missing.")
            }
            let constraintStart = self.constraintGlobals.count
            var valid = true
            for (name, value) in edge.target.properties {
                guard let external = externals[name] else { continue }
                let matchesPrevious =
                    (edge.target.type == .read && external.mode == .output)
                    || (edge.target.type == .write && external.mode == .input)
                if matchesPrevious {
                    guard let previous = node.properties[name] else {
                        throw StorageError.invalidInput(message: "Previous external value is missing.")
                    }
                    valid = valid && value == previous
                } else if edge.target.type == .read {
                    guard let global = reverse?[name] else {
                        throw StorageError.invalidInput(message: "External mapping is missing.")
                    }
                    if let globalIndex = globals.firstIndex(of: global) {
                        self.constraintGlobals.append(Int32(globalIndex))
                        self.constraintValues.append(try Self.valueID(value, values: &values))
                    }
                }
            }
            guard self.constraintGlobals.count <= Int(UInt32.max) else {
                throw StorageError.invalidInput(message: "GPU constraint capacity exceeded.")
            }
            self.edgeTargets.append(targetID)
            self.edgeStatic.append(valid ? 1 : 0)
            self.constraintStarts.append(UInt32(constraintStart))
            self.constraintCounts.append(UInt32(self.constraintGlobals.count - constraintStart))
        }
        for (globalIndex, name) in globals.enumerated() {
            guard let localName = mapping[name], let property = node.properties[localName],
                let signal = externals[localName]
            else { continue }
            let offset = source * globals.count + globalIndex
            self.contributionKinds[offset] =
                (node.type == .read && signal.mode == .output)
                    || (node.type == .write && signal.mode == .input) ? 2 : 1
            self.contributionValues[offset] = try Self.valueID(property, values: &values)
        }
    }

    /// Assign a compact global-value identifier.
    private static func valueID(_ value: SignalLiteral, values: inout [SignalLiteral: Int32]) throws -> Int32
    {
        if let id = values[value] { return id }
        guard values.count < Int(Int32.max) else {
            throw StorageError.invalidInput(message: "GPU global-value capacity exceeded.")
        }
        let id = Int32(values.count)
        values[value] = id
        return id
    }

    /// Release staging arrays after copying them into Metal buffers, retaining only decoding metadata.
    mutating func releaseShaderTables() {
        self.nodeBase.removeAll()
        self.edgeStarts.removeAll()
        self.edgeCounts.removeAll()
        self.edgeTargets.removeAll()
        self.edgeStatic.removeAll()
        self.constraintStarts.removeAll()
        self.constraintCounts.removeAll()
        self.constraintGlobals.removeAll()
        self.constraintValues.removeAll()
        self.contributionKinds.removeAll()
        self.contributionValues.removeAll()
    }

    /// Pack a tuple of component UUIDs into a combined key.
    func key(ids: [UUID]) -> UInt64? {
        guard ids.count == self.instances.count else { return nil }
        var key: UInt64 = 0
        for index in ids.indices {
            guard let local = self.indices[index][ids[index]] else { return nil }
            key |= UInt64(local) << UInt64(self.shifts[index])
        }
        return key
    }

    /// Recover component UUIDs from a combined packed key.
    func ids(key: UInt64) throws -> [UUID] {
        try self.instances.indices.map { index in
            let local = Int((key >> UInt64(self.shifts[index])) & self.masks[index])
            guard self.nodeIDs[index].indices.contains(local) else {
                throw StorageError.corruptedStore(message: "GPU returned an invalid component index.")
            }
            return self.nodeIDs[index][local]
        }
    }
}
