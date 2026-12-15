import Foundation
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines
import VHDLParsing

/// Per-instance source data encoded into the packed GPU tables.
private struct StoreGPUComponentSource {
    /// The source node.
    let node: Node
    /// The source's outgoing edges with stored target IDs.
    let edges: [EdgeView]
    /// The source component instance.
    let instance: LLFSMInstance
    /// External signal definitions for the source instance.
    let externals: [VariableName: PortSignal]
    /// The source instance's mapping from global to local names.
    let mapping: [ArrangementVariableName: VariableName]
    /// The source instance's mapping from local to global names.
    let reverse: [VariableName: ArrangementVariableName]?
    /// The instance's index in the packed table.
    let instanceIndex: Int
    /// The source node's local index.
    let localIndex: Int
}

/// Shared values used while encoding all component sources.
private struct StoreGPUEncodingContext {
    /// The arrangement being packed.
    let arrangement: Arrangement
    /// Sorted global-variable names.
    let globals: [ArrangementVariableName]
    /// Compact IDs assigned to distinct signal values.
    var values: [SignalLiteral: Int32] = [:]
}

/// Aggregated wall-clock timings for component adjacency preparation.
struct StoreGPUPreparationProfile: Sendable {
    /// Source adjacency lists read.
    var sources = 0
    /// Edges read from the component stores.
    var edges = 0
    /// Wall time reading raw adjacency from SQLite.
    var sqliteReadSeconds: TimeInterval = 0
    /// Wall time decoding SQLite payloads.
    var sqliteDecodeSeconds: TimeInterval = 0
    /// Wall time reading and decoding other stores.
    var otherReadSeconds: TimeInterval = 0
    /// Wall time encoding GPU input tables.
    var encodingSeconds: TimeInterval = 0
    /// Last periodic reporting time.
    private var lastReport = ProcessInfo.processInfo.systemUptime

    /// Format cumulative preparation measurements.
    var description: String {
        "GPU preparation profile: \(ProgressOutput.number(self.sources)) sources, "
            + "\(ProgressOutput.number(self.edges)) edges | "
            + String(
                format: "SQLite reads %.2fs, SQLite decoding %.2fs, "
                    + "other store reads %.2fs, table encoding %.2fs",
                self.sqliteReadSeconds, self.sqliteDecodeSeconds, self.otherReadSeconds, self.encodingSeconds
            )
    }

    /// Emit measurements periodically during long preparation stages.
    mutating func reportIfDue() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - self.lastReport >= 10 else { return }
        self.lastReport = now
        FileHandle.standardOutput.write(Data("\n\(ProgressOutput.message(self.description))\n".utf8))
    }
}

/// A bounded set of complete GPU adjacency lists expressed as packed keys.
@usableFromInline
struct StoreGPUBatch: Sendable {
    /// Source keys in adjacency-list order.
    @usableFromInline let sources: [UInt64]
    /// Number of targets per source.
    @usableFromInline let counts: [UInt32]
    /// Target keys grouped by source.
    @usableFromInline let targets: [UInt64]
    /// Discovered but not yet expanded combined nodes after this batch.
    @usableFromInline let pendingCount: Int
    /// Combined nodes expanded through this batch.
    @usableFromInline let processedCount: Int

    /// Create a batch with optional traversal counters for test fixtures and legacy adapters.
    @inlinable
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
@usableFromInline
struct StoreGPUInput: Sendable {
    /// Component instances in packed-key order.
    @usableFromInline let instances: [LLFSMInstance]
    /// Component UUIDs indexed by their packed local index.
    @usableFromInline var nodeIDs: [[UUID]] = []
    /// Packed local indices keyed by component UUID.
    @usableFromInline var indices: [[UUID: UInt32]] = []
    /// Bit positions of local node indices.
    @usableFromInline var shifts: [UInt32] = []
    /// Bit masks of local node indices.
    @usableFromInline var masks: [UInt64] = []
    /// Base node offset for each instance.
    @usableFromInline var nodeBase: [UInt32] = []
    /// Starting transition offset per node.
    @usableFromInline var edgeStarts: [UInt32] = []
    /// Outgoing transition count per node.
    @usableFromInline var edgeCounts: [UInt32] = []
    /// Packed local target index per transition.
    @usableFromInline var edgeTargets: [UInt32] = []
    /// Whether each transition satisfies local static constraints.
    @usableFromInline var edgeStatic: [UInt8] = []
    /// Starting global constraint offset per transition.
    @usableFromInline var constraintStarts: [UInt32] = []
    /// Global constraint count per transition.
    @usableFromInline var constraintCounts: [UInt32] = []
    /// Global index per constraint.
    @usableFromInline var constraintGlobals: [Int32] = []
    /// Value index per constraint.
    @usableFromInline var constraintValues: [Int32] = []
    /// Global contribution kind per node and global variable.
    @usableFromInline var contributionKinds: [UInt8] = []
    /// Global contribution value per node and global variable.
    @usableFromInline var contributionValues: [Int32] = []
    /// Source transition cost for nodes of the leading instance.
    @usableFromInline var leadCosts: [Cost?] = []
    /// Maximum outgoing degree of a component node.
    @usableFromInline var maxEdges = 1
    /// Number of global variables used by the shader.
    @usableFromInline var globalCount = 0
    /// Optional aggregate preparation measurements.
    var preparationProfile: StoreGPUPreparationProfile?

    /// Prepare shader tables from stable component stores; return nil for unsupported key geometry.
    static func prepare(
        arrangement: Arrangement,
        components: [LLFSMInstance: any KripkeStructureStore],
        profile: Bool = false,
        progress: @Sendable (_ stage: String, _ done: Int, _ total: Int) async -> Void = { _, _, _ in }
    ) async throws -> Self? {
        let instances = arrangement.allInstances.sorted { $0.name < $1.name }
        let globals = arrangement.globalVariables.sorted()
        guard !instances.isEmpty, instances.count <= 64, globals.count <= 64 else { return nil }
        var result = Self(instances: instances)
        result.globalCount = globals.count
        var totalBits = 0
        var expected = 0
        for instance in instances {
            guard let store = components[instance] else {
                throw StorageError.invalidInput(message: "A component store is missing.")
            }
            expected += try await store.nodeCount
        }
        var read = 0
        await progress("Reading component node IDs", read, expected)
        for instance in instances {
            guard let store = components[instance] else {
                throw StorageError.invalidInput(message: "A component store is missing.")
            }
            let (ids, indices) = try await Self.componentIDs(
                in: store,
                read: &read,
                total: expected,
                progress: progress
            )
            guard !ids.isEmpty else { return nil }
            let bits = max(1, UInt64.bitWidth - UInt64(ids.count - 1).leadingZeroBitCount)
            guard totalBits + bits <= UInt64.bitWidth else { return nil }
            result.shifts.append(UInt32(totalBits))
            result.masks.append(bits == UInt64.bitWidth ? .max : (1 << UInt64(bits)) - 1)
            totalBits += bits
            result.nodeIDs.append(ids)
            result.indices.append(indices)
        }
        var context = StoreGPUEncodingContext(arrangement: arrangement, globals: globals)
        let total = result.nodeIDs.reduce(0) { $0 + $1.count }
        var encoded = 0
        var measurements: StoreGPUPreparationProfile? = profile ? StoreGPUPreparationProfile() : nil
        await progress("Encoding component nodes", encoded, total)
        for (index, instance) in instances.enumerated() {
            guard let store = components[instance] else {
                throw StorageError.invalidInput(message: "A component store is missing.")
            }
            guard
                try await result.encodeComponent(
                    instance: instance,
                    index: index,
                    store: store,
                    context: &context,
                    encoded: &encoded,
                    total: total,
                    profile: &measurements,
                    progress: progress
                )
            else { return nil }
        }
        result.preparationProfile = measurements
        return result
    }

    /// Read stable IDs for one component store and assign packed local indices.
    private static func componentIDs(
        in store: any KripkeStructureStore,
        read: inout Int,
        total: Int,
        progress: @Sendable (_ stage: String, _ done: Int, _ total: Int) async -> Void
    ) async throws -> (ids: [UUID], indices: [UUID: UInt32]) {
        var ids: [UUID] = []
        var indices: [UUID: UInt32] = [:]
        func append(_ pageIDs: [UUID]) throws {
            for id in pageIDs {
                guard indices[id] == nil, ids.count < Int(UInt32.max) else {
                    throw StorageError.corruptedStore(
                        message: "Missing, repeated, or excessive component IDs."
                    )
                }
                indices[id] = UInt32(ids.count)
                ids.append(id)
            }
        }
        if let sqlite = store as? SQLiteStore {
            var sequence: Int64 = 0
            while true {
                try Task.checkCancellation()
                let page = try await sqlite.nodeIDs(after: sequence, limit: 16384)
                guard !page.ids.isEmpty else { break }
                try append(page.ids)
                sequence = page.last
                read += page.ids.count
                await progress("Reading component node IDs", read, total)
            }
            return (ids, indices)
        }
        var cursor: StoreCursor?
        repeat {
            try Task.checkCancellation()
            let page = try await store.nodes(after: cursor, limit: 1024)
            try append(page.items.map(\.id))
            read += page.items.count
            await progress("Reading component node IDs", read, total)
            cursor = page.nextCursor
        } while cursor != nil
        return (ids, indices)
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

    /// Read and encode all source pages for one component instance.
    private mutating func encodeComponent(
        instance: LLFSMInstance,
        index: Int,
        store: any KripkeStructureStore,
        context: inout StoreGPUEncodingContext,
        encoded: inout Int,
        total: Int,
        profile: inout StoreGPUPreparationProfile?,
        progress: @Sendable (_ stage: String, _ done: Int, _ total: Int) async -> Void
    ) async throws -> Bool {
        let base = self.edgeStarts.count
        guard base <= Int(UInt32.max) else { return false }
        self.nodeBase.append(UInt32(base))
        let count = self.nodeIDs[index].count
        self.edgeStarts.append(contentsOf: repeatElement(0, count: count))
        self.edgeCounts.append(contentsOf: repeatElement(0, count: count))
        self.contributionKinds.append(contentsOf: repeatElement(0, count: count * context.globals.count))
        self.contributionValues.append(contentsOf: repeatElement(-1, count: count * context.globals.count))
        if index == 0 { self.leadCosts = Array(repeating: nil, count: count) }
        let externals = context.arrangement.externals(instance: instance)
        let mapping = context.arrangement.externalMappings[instance.name] ?? [:]
        let reverse = context.arrangement.reverseExternalMappings[instance.name]
        let sqlite = store as? SQLiteStore
        var sequence: Int64 = 0
        var start = 0
        while start < count {
            try Task.checkCancellation()
            let pages: [EdgePage]
            if let sqlite {
                let readStart = profile == nil ? 0 : ProcessInfo.processInfo.systemUptime
                let raw = try await sqlite.rawAdjacency(after: sequence, limit: min(4096, count - start))
                if profile != nil {
                    profile?.sqliteReadSeconds += ProcessInfo.processInfo.systemUptime - readStart
                }
                sequence = raw.last
                let decodeStart = profile == nil ? 0 : ProcessInfo.processInfo.systemUptime
                pages = try await Self.decode(raw.sources)
                if profile != nil {
                    profile?.sqliteDecodeSeconds += ProcessInfo.processInfo.systemUptime - decodeStart
                }
            } else {
                let ids = Array(self.nodeIDs[index][start..<(start + min(1024, count - start))])
                let readStart = profile == nil ? 0 : ProcessInfo.processInfo.systemUptime
                pages = try await store.edges(nodes: ids)
                if profile != nil {
                    profile?.otherReadSeconds += ProcessInfo.processInfo.systemUptime - readStart
                }
            }
            let end = start + pages.count
            guard !pages.isEmpty, end <= count,
                pages.map(\.node.id).elementsEqual(self.nodeIDs[index][start..<end])
            else {
                throw StorageError.corruptedStore(message: "Component store changed during GPU setup.")
            }
            let encodeStart = profile == nil ? 0 : ProcessInfo.processInfo.systemUptime
            for (offset, page) in pages.enumerated() {
                try self.encode(
                    StoreGPUComponentSource(
                        node: page.node.node,
                        edges: page.edges,
                        instance: instance,
                        externals: externals,
                        mapping: mapping,
                        reverse: reverse,
                        instanceIndex: index,
                        localIndex: start + offset
                    ),
                    context: &context
                )
            }
            if profile != nil {
                profile?.encodingSeconds += ProcessInfo.processInfo.systemUptime - encodeStart
                profile?.sources += pages.count
                profile?.edges += pages.reduce(0) { $0 + $1.edges.count }
                profile?.reportIfDue()
            }
            encoded += end - start
            await progress("Encoding component nodes", encoded, total)
            start = end
        }
        return true
    }

    /// Decode raw SQLite adjacency lists on all cores.
    private static func decode(_ sources: [SQLiteRawAdjacency]) async throws -> [EdgePage] {
        try await sources.orderedChunkMap(minimumChunk: 16) { chunk in
            let decoder = SQLiteStore.makeDecoder()
            var costs: [Data: Cost] = [:]
            return try chunk.map { raw in
                var edges: [EdgeView] = []
                edges.reserveCapacity(raw.targets.count)
                for (target, (payload, costData)) in zip(raw.targets, zip(raw.targetPayloads, raw.costs)) {
                    let cost = try costs[costData] ?? decoder.decode(Cost.self, from: costData)
                    costs[costData] = cost
                    let node = try decoder.decode(Node.self, from: payload)
                    edges.append(EdgeView(target: NodeView(id: target, node: node), cost: cost))
                }
                let node = try decoder.decode(Node.self, from: raw.payload)
                return EdgePage(node: NodeView(id: raw.id, node: node), edges: edges)
            }
        }
    }

    /// Encode one component source's transitions and global contributions.
    private mutating func encode(
        _ source: StoreGPUComponentSource,
        context: inout StoreGPUEncodingContext
    ) throws {
        guard source.edges.count <= Int(UInt32.max),
            self.edgeTargets.count <= Int(UInt32.max) - source.edges.count
        else {
            throw StorageError.invalidInput(message: "Component GPU edge capacity exceeded.")
        }
        if let first = source.edges.first, !source.edges.allSatisfy({ $0.cost == first.cost }) {
            throw StorageError.invalidInput(message: "Component edges have inconsistent costs.")
        }
        let nodeOffset = Int(self.nodeBase[source.instanceIndex]) + source.localIndex
        self.edgeStarts[nodeOffset] = UInt32(self.edgeTargets.count)
        self.edgeCounts[nodeOffset] = UInt32(source.edges.count)
        self.maxEdges = max(self.maxEdges, source.edges.count)
        if source.instanceIndex == 0 { self.leadCosts[source.localIndex] = source.edges.first?.cost }
        for edge in source.edges {
            try self.encodeEdge(edge, source: source, context: &context)
        }
        try self.encodeContributions(source, offset: nodeOffset, context: &context)
    }

    /// Encode one edge's static validity and global constraints.
    private mutating func encodeEdge(
        _ edge: EdgeView,
        source: StoreGPUComponentSource,
        context: inout StoreGPUEncodingContext
    ) throws {
        guard let target = self.indices[source.instanceIndex][edge.target.id] else {
            throw StorageError.corruptedStore(message: "Component edge target is missing.")
        }
        let targetNode = edge.target.node
        let constraintStart = self.constraintGlobals.count
        var valid = true
        for (name, value) in targetNode.properties {
            guard let external = source.externals[name] else { continue }
            let matchesPrevious =
                (targetNode.type == .read && external.mode == .output)
                || (targetNode.type == .write && external.mode == .input)
            if matchesPrevious {
                guard let previous = source.node.properties[name] else {
                    throw StorageError.invalidInput(message: "Previous external value is missing.")
                }
                valid = valid && value == previous
            } else if targetNode.type == .read {
                guard let global = source.reverse?[name] else {
                    throw StorageError.invalidInput(message: "External mapping is missing.")
                }
                if let globalIndex = context.globals.firstIndex(of: global) {
                    self.constraintGlobals.append(Int32(globalIndex))
                    self.constraintValues.append(try Self.valueID(value, values: &context.values))
                }
            }
        }
        guard self.constraintGlobals.count <= Int(UInt32.max) else {
            throw StorageError.invalidInput(message: "GPU constraint capacity exceeded.")
        }
        self.edgeTargets.append(target)
        self.edgeStatic.append(valid ? 1 : 0)
        self.constraintStarts.append(UInt32(constraintStart))
        self.constraintCounts.append(UInt32(self.constraintGlobals.count - constraintStart))
    }

    /// Encode one node's contribution to each global variable.
    private mutating func encodeContributions(
        _ source: StoreGPUComponentSource,
        offset: Int,
        context: inout StoreGPUEncodingContext
    ) throws {
        for (globalIndex, name) in context.globals.enumerated() {
            guard let localName = source.mapping[name], let property = source.node.properties[localName],
                let signal = source.externals[localName]
            else { continue }
            let index = offset * context.globals.count + globalIndex
            self.contributionKinds[index] =
                (source.node.type == .read && signal.mode == .output)
                    || (source.node.type == .write && signal.mode == .input) ? 2 : 1
            self.contributionValues[index] = try Self.valueID(property, values: &context.values)
        }
    }

    /// Release staging arrays after copying them into Metal buffers, retaining only decoding metadata.
    @inlinable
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
    @inlinable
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
    @inlinable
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
