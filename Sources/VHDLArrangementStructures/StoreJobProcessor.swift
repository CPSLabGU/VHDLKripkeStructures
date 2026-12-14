import Foundation
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines
import VHDLParsing

// swiftlint:disable type_body_length

/// A store-backed traversal independent of the legacy graph-valued job processor.
@usableFromInline
actor StoreJobProcessor<Store: KripkeStructureStore> {
    /// A pending combined state, retaining only component and output identifiers.
    @usableFromInline
    struct PendingJob: Sendable {
        /// The output node to expand.
        @usableFromInline let outputID: UUID
        /// Component IDs in instance order.
        @usableFromInline let componentIDs: [UUID]

        /// Create a pending job with the given output and component IDs.
        @inlinable
        init(outputID: UUID, componentIDs: [UUID]) {
            self.outputID = outputID
            self.componentIDs = componentIDs
        }
    }

    /// A successor paired with its component identifiers.
    private struct ComponentTarget: Sendable {
        /// The scoped target payload used only during expansion.
        let scoped: ScopedNode
        /// The component store's identifier.
        let id: UUID
    }

    /// The changes from expanding one source.
    private struct Expansion: Sendable {
        /// The source output identifier.
        let source: UUID
        /// Unique outgoing edges in successor order.
        let edges: [Edge]
        /// Component identifiers aligned one-to-one with edges.
        let successors: [[UUID]]
    }

    /// State shared while expanding one component of a combined node.
    private struct ComponentExpansionContext {
        /// The combined source being expanded.
        let job: PendingJob
        /// The decoded combined node.
        let combined: CombinedNode
        /// Current arrangement-global values.
        let globals: [ArrangementVariableName: SignalLiteral]
        /// Component instances in key order.
        let instances: [LLFSMInstance]
        /// Component stores indexed by instance.
        let components: [LLFSMInstance: any KripkeStructureStore]
        /// The arrangement being composed.
        let arrangement: Arrangement
    }

    /// The filtered component successors and their common transition cost.
    private struct ComponentExpansion {
        /// The transition cost shared by this component's edges.
        let cost: Cost
        /// Accepted targets paired with their stored IDs.
        let targets: [ComponentTarget]
    }

    /// The arrangement being composed.
    @usableFromInline let arrangement: Arrangement
    /// Immutable component graph stores.
    @usableFromInline let components: [LLFSMInstance: any KripkeStructureStore]
    /// The mutated output graph.
    @usableFromInline let output: Store
    /// Instances in the same order used by CombinedNode.
    @usableFromInline let instances: [LLFSMInstance]
    /// Whether a traversal is active.
    private var running = false
    /// Progress state for the current traversal.
    @usableFromInline var progress = StoreJobProgress()

    /// Create a store-only processor without querying or mutating any graph.
    @inlinable
    init(arrangement: Arrangement, components: [LLFSMInstance: any KripkeStructureStore], output: Store) {
        self.arrangement = arrangement
        self.components = components
        self.output = output
        self.instances = arrangement.allInstances.sorted { $0.name < $1.name }
    }

    /// Resolve only the component payloads needed for one combined state.
    static func combinedNode(
        ids: [UUID],
        instances: [LLFSMInstance],
        components: [LLFSMInstance: any KripkeStructureStore]
    ) async throws -> CombinedNode {
        guard ids.count == instances.count else {
            throw StorageError.invalidInput(message: "Component ID count does not match the arrangement.")
        }
        var nodes: [Node] = []
        for (instance, id) in zip(instances, ids) {
            guard let store = components[instance] else {
                throw StorageError.invalidInput(message: "A component store is missing.")
            }
            let values = try await store.nodes(ids: [id])
            guard values.count == 1 else {
                throw StorageError.corruptedStore(
                    message: "The component store returned an incorrect node count."
                )
            }
            nodes.append(values[0])
        }
        return CombinedNode(nodes: nodes, instances: instances)
    }

    /// Read point adjacency lists and preserve the legacy global-filtering and cost rules.
    private static func expand(
        _ job: PendingJob,
        instances: [LLFSMInstance],
        components: [LLFSMInstance: any KripkeStructureStore],
        arrangement: Arrangement
    ) async throws -> Expansion {
        let combined = try await Self.combinedNode(
            ids: job.componentIDs,
            instances: instances,
            components: components
        )
        let context = ComponentExpansionContext(
            job: job,
            combined: combined,
            globals: Job(node: combined, arrangement: arrangement).globalProperties,
            instances: instances,
            components: components,
            arrangement: arrangement
        )
        var factors: [[ComponentTarget]] = []
        var cost: Cost?
        for index in instances.indices {
            let result = try await Self.componentExpansion(at: index, context: context)
            if index == 0 { cost = result.cost }
            factors.append(result.targets)
        }
        guard let cost else { throw StorageError.invalidInput(message: "The arrangement has no components.") }
        var edges: [Edge] = []
        var successors: [[UUID]] = []
        var seen: Set<Edge> = []
        for combination in factors.lazyCartesianProduct {
            try Task.checkCancellation()
            let edge = Edge(
                target: Node(
                    node: CombinedNode(scopedNodes: combination.map(\.scoped)),
                    arrangement: arrangement
                ),
                cost: cost
            )
            if seen.insert(edge).inserted {
                edges.append(edge)
                successors.append(combination.map(\.id))
            }
        }
        guard !edges.isEmpty else {
            throw StorageError.invalidInput(message: "A combined source has no valid successor.")
        }
        return Expansion(source: job.outputID, edges: edges, successors: successors)
    }

    /// Filter one component's transitions against the combined node's global values.
    private static func componentExpansion(
        at index: Int,
        context: ComponentExpansionContext
    ) async throws -> ComponentExpansion {
        guard let store = context.components[context.instances[index]] else {
            throw StorageError.invalidInput(message: "A component store is missing.")
        }
        let edges = try await store.edges(node: context.job.componentIDs[index])
        guard let first = edges.first, edges.allSatisfy({ $0.cost == first.cost }) else {
            throw StorageError.invalidInput(
                message: "Component edges are empty or have inconsistent costs."
            )
        }
        let accepted = edges.filter {
            $0.hasSameGlobals(
                instance: context.instances[index],
                previousState: context.combined.nodes[index].properties,
                globals: context.globals,
                arrangement: context.arrangement
            )
        }
        let ids = try await store.ids(nodes: accepted.map(\.target))
        guard ids.count == accepted.count else {
            throw StorageError.corruptedStore(message: "The component store returned an incorrect ID count.")
        }
        let targets = try zip(accepted, ids)
            .map { edge, id in
                guard let id else {
                    throw StorageError.corruptedStore(
                        message: "An edge target is missing from its component store."
                    )
                }
                return ComponentTarget(
                    scoped: ScopedNode(instance: context.instances[index], node: edge.target),
                    id: id
                )
            }
        return ComponentExpansion(cost: first.cost, targets: targets)
    }

    /// Construct the combined graph, returning only after all writes complete.
    func run(engine: Engine) async throws {
        guard !self.running else {
            throw StorageError.invalidInput(message: "The store processor is already running.")
        }
        guard !self.instances.isEmpty, self.instances.allSatisfy({ self.components[$0] != nil }) else {
            throw StorageError.invalidInput(message: "A component store is required for every instance.")
        }
        self.running = true
        defer { self.running = false }
        self.progress = StoreJobProgress()
        try Task.checkCancellation()
        let factors = try await self.initialFactors()
        try Task.checkCancellation()
        try await self.output.reset()
        var pending: [PendingJob] = []
        var scheduled: Set<UUID> = []
        for ids in factors.lazyCartesianProduct {
            try Task.checkCancellation()
            let combined = try await Self.combinedNode(
                ids: ids,
                instances: self.instances,
                components: self.components
            )
            let id = try await self.output.addNode(node: Node(node: combined, arrangement: self.arrangement))
            try await self.output.makeInitial(node: id)
            if scheduled.insert(id).inserted {
                pending.append(PendingJob(outputID: id, componentIDs: ids))
            }
        }
        print("Folding Kripke structures together...")
        self.progress.report(pending: pending.count, inFlight: 0, processed: 0, force: true)
        #if canImport(Metal)
        if engine != .CPU, try await self.expandGPU(pending: pending) {
            self.progress.report(
                pending: 0,
                inFlight: 0,
                processed: self.progress.processedCount,
                force: true
            )
            self.progress.finish()
            print("...Done!")
            let nodesCount = try await self.output.nodeCount
            let edgesCount = try await self.output.edgeCount
            print("Number of nodes: \(nodesCount)")
            print("Number of edges: \(edgesCount)")
            print("Number of initial nodes: \(try await self.output.initialNodeCount)")
            print("Cyclomatic complexity: \(edgesCount - nodesCount + 2)")
            return
        }
        #endif
        try await self.expandCPU(pending: pending, scheduled: scheduled)
    }

    /// Report GPU traversal counts from its isolated streaming callback.
    func reportGPUProgress(pending: Int, processed: Int) {
        self.progress.report(pending: pending, inFlight: 0, processed: processed)
    }

    /// Report how much component data has been encoded for the GPU.
    func reportGPUPreparation(stage: String, done: Int, total: Int) {
        self.progress.reportPreparation(stage: stage, done: done, total: total)
    }

    /// Report GPU output persisted to the store, which can dominate runtime while buffers flush.
    func reportGPUWrite(_ batch: StoreGPUBatch) {
        self.progress.reportWritten(
            sources: batch.sources.count,
            pending: batch.pendingCount,
            processed: batch.processedCount
        )
    }

    /// Page and filter component initial states, retaining only accepted UUIDs.
    private func initialFactors() async throws -> [[UUID]] {
        var factors: [[UUID]] = []
        for instance in self.instances {
            guard let store = self.components[instance],
                let mapping = self.arrangement.reverseExternalMappings[instance.name]
            else {
                throw StorageError.invalidInput(message: "Component mapping is missing for \(instance.name).")
            }
            var ids: [UUID] = []
            var cursor: StoreCursor?
            repeat {
                try Task.checkCancellation()
                let page = try await store.initialNodes(after: cursor, limit: 1024)
                let reachable = try page.items.lazy.map(\.node)
                    .filter { node in
                        try node.properties.allSatisfy { property in
                            guard let name = mapping[property.key],
                                self.arrangement.globalVariables.contains(name)
                            else {
                                return true
                            }
                            guard let value = self.arrangement.startState[name] else {
                                throw StorageError.invalidInput(
                                    message: "An initial global value is missing."
                                )
                            }
                            return property.value == value
                        }
                    }
                for id in try await store.ids(nodes: reachable) {
                    guard let id else {
                        throw StorageError.corruptedStore(
                            message: "An initial component node has no identifier."
                        )
                    }
                    ids.append(id)
                }
                cursor = page.nextCursor
            } while cursor != nil
            factors.append(ids)
        }
        return factors
    }

    // swiftlint:disable:next function_body_length
    /// Expand a bounded number of jobs concurrently, scheduling each output UUID once.
    private func expandCPU(pending initial: [PendingJob], scheduled initialScheduled: Set<UUID>) async throws
    {
        var pending = initial
        var scheduled = initialScheduled
        let workerCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let instances = self.instances
        let components = self.components
        let arrangement = self.arrangement
        var inFlight = 0
        var jobsProcessed = 0
        // swiftlint:disable:next closure_body_length
        try await withThrowingTaskGroup(of: Expansion.self) { group in
            while !pending.isEmpty || inFlight > 0 {
                try Task.checkCancellation()
                while inFlight < workerCount, let job = pending.popLast() {
                    inFlight += 1
                    jobsProcessed += 1
                    group.addTask {
                        try await Self.expand(
                            job,
                            instances: instances,
                            components: components,
                            arrangement: arrangement
                        )
                    }
                    self.progress.report(
                        pending: pending.count,
                        inFlight: inFlight,
                        processed: jobsProcessed
                    )
                }
                guard let expansion = try await group.next() else { break }
                inFlight -= 1
                try Task.checkCancellation()
                let ids = try await self.output.addEdges(node: expansion.source, edges: expansion.edges)
                guard ids.count == expansion.successors.count else {
                    throw StorageError.corruptedStore(
                        message: "The store returned an incorrect target ID count."
                    )
                }
                for (id, componentIDs) in zip(ids, expansion.successors) where scheduled.insert(id).inserted {
                    pending.append(PendingJob(outputID: id, componentIDs: componentIDs))
                }
                self.progress.report(pending: pending.count, inFlight: inFlight, processed: jobsProcessed)
            }
        }
        self.progress.report(pending: 0, inFlight: 0, processed: jobsProcessed, force: true)
        self.progress.finish()
        print("...Done!")
    }

}

// swiftlint:enable type_body_length
