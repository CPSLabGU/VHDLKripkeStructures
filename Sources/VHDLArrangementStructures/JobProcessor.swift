import Foundation
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines
import VHDLParsing

/// A job processor that manages the expansion of jobs and the combination of Kripke structures into a single
/// graph.
actor JobProcessor<Store: KripkeStructureStore> {

    /// The graph changes produced by expanding a job.
    private struct JobExpansion: Sendable {
        /// The node from which the edges originate.
        @usableFromInline let sourceNode: Node

        /// The jobs reached by the edges.
        @usableFromInline let jobs: [Job]

        /// The outgoing edges of the source node.
        @usableFromInline let edges: [Edge]

        /// Property initialiser.
        @inlinable
        init(sourceNode: Node, jobs: [Job], edges: [Edge]) {
            self.sourceNode = sourceNode
            self.jobs = jobs
            self.edges = edges
        }

        // swiftlint:disable function_body_length

        /// Compute the outgoing edges and successor jobs without modifying the graph.
        @inlinable
        init(
            job: Job,
            arrangement: Arrangement,
            kripkeStructures: [LLFSMInstance: KripkeStructure]
        ) {
            let sourceNode = Node(node: job.node, arrangement: arrangement)
            let structures = job.node.instances.compactMap { kripkeStructures[$0] }
            guard structures.count == job.node.instances.count else {
                fatalError("Kripke structures not found for all instances in the combined node")
            }
            let edges = structures.indices.map {
                guard let edges = structures[$0].edges[job.node.nodes[$0]] else {
                    fatalError(
                        "Edges not found for node \(job.node.nodes[$0]) in "
                            + "kripke structure \(structures[$0])"
                    )
                }
                return edges
            }
            guard !edges.isEmpty, edges.allSatisfy({ !$0.isEmpty }),
                edges.allSatisfy({ edgeList in edgeList.allSatisfy { edgeList[0].cost == $0.cost } })
            else {
                fatalError("Edges are either empty or have inconsistent costs for combined node \(job)")
            }
            let cost = edges[0][0].cost
            let globalProperties = job.globalProperties
            let scopedNodes = edges.indices.map { index in
                edges[index]
                    .filter {
                        $0.hasSameGlobals(
                            instance: job.node.instances[index],
                            previousState: job.node.nodes[index].properties,
                            globals: globalProperties,
                            arrangement: arrangement
                        )
                    }
                    .map {
                        ScopedNode(instance: job.node.instances[index], node: $0.target)
                    }
            }
            let jobs: [Job]
            if scopedNodes.allSatisfy({ !$0.isEmpty }) {
                jobs = scopedNodes
                    .lazyCartesianProduct
                    .map {
                        Job(node: CombinedNode(scopedNodes: $0), arrangement: arrangement)
                    }
            } else {
                jobs = []
            }
            var seenEdges: Set<Edge> = []
            let newEdges = jobs.compactMap {
                let edge = Edge(target: Node(node: $0.node, arrangement: arrangement), cost: cost)
                return seenEdges.insert(edge).inserted ? edge : nil
            }
            self.init(sourceNode: sourceNode, jobs: jobs, edges: newEdges)
        }
    }

    /// The graph store used to accumulate generated nodes and transitions.
    @usableFromInline let store: Store

    // swiftlint:enable function_body_length

    /// An array of jobs to process.
    @usableFromInline var jobs: [Job] = []

    /// Whether the job processor is currently running.
    @usableFromInline var isRunning: Bool = false {
        willSet {
            if newValue && isRunning {
                fatalError("You cannot start simultaneous job processing within the same instance.")
            }
        }
    }

    /// Initialize a job processor with its graph store.
    @inlinable
    init(store: Store) {
        self.store = store
    }

    // swiftlint:disable function_body_length cyclomatic_complexity

    /// Create a combined kripke structure from all machines in the arrangement.
    /// - Parameters:
    ///   - arrangement: The arrangement containing the machines.
    ///   - kripkeStructures: A dictionary mapping machine instances to their kripke structures.
    /// - Throws: An error if the kripke structure cannot be created.
    func combineKripkeStructures(
        arrangement: Arrangement,
        kripkeStructures: [LLFSMInstance: KripkeStructure],
        engine: Engine
    ) async throws -> KripkeStructure {
        self.isRunning = true
        defer { self.isRunning = false }
        try await self.store.reset()
        let startState = arrangement.startState
        let globals = arrangement.globalVariables
        ProgressOutput.log("Finding reachable initial nodes...")
        try? FileHandle.standardOutput.synchronize()
        let scopedNodes = await arrangement.allInstances
            .concurrentMap { instance in
                guard let structure = kripkeStructures[instance],
                    let mapping = arrangement.reverseExternalMappings[instance.name]
                else {
                    fatalError("Kripke structure not found for machine instance \(instance)")
                }
                let reachableInitialStates = structure.initialStates
                    .filter {
                        $0.properties.allSatisfy {
                            guard let arrangementName = mapping[$0.key], globals.contains(arrangementName)
                            else {
                                return true
                            }
                            guard let startValue = startState[arrangementName] else {
                                fatalError(
                                    "Cannot find corresponding initial value for variable \(arrangementName)."
                                )
                            }
                            return startValue == $0.value
                        }
                    }
                // print(
                //     "Reduced \(structure.initialStates.count) initial states to "
                //         + "\(reachableInitialStates.count) in \(instance.name)"
                // )
                // print("Initial states: \(structure.initialStates.sorted())")
                return reachableInitialStates.map { ScopedNode(instance: instance, node: $0) }
            }
        var scheduledJobs: Set<Job> = []
        var initialNodes: Set<Node> = []
        var initialCount = 0
        self.jobs = []
        for combination in scopedNodes.lazyCartesianProduct {
            let combinedNode = CombinedNode(scopedNodes: combination)
            let job = Job(node: combinedNode, arrangement: arrangement)
            if scheduledJobs.insert(job).inserted {
                self.jobs.append(job)
            }
            initialNodes.insert(Node(node: combinedNode, arrangement: arrangement))
            initialCount += 1
        }
        ProgressOutput.log("Found \(ProgressOutput.number(initialCount)) initial nodes.")
        ProgressOutput.log("Folding Kripke structures together...")
        let initialNodeIDs = try await self.store.addNodes(nodes: Array(initialNodes))
        try await self.store.makeInitial(nodes: initialNodeIDs.map(\.id))
        var dispatchedNodes: Set<Node> = []
        var lastProgressUpdate = -Double.infinity
        var jobsProcessed = 0
        var inFlight = 0
        var jobDeltaStore = JobDeltaStore()
        var lastJobCount = self.jobs.count
        var deltas = 0
        var numberOfDeltas = 0
        func showJobsLeft(force: Bool = false) {
            let now = ProcessInfo.processInfo.systemUptime
            guard force || now - lastProgressUpdate >= 0.1 else { return }
            lastProgressUpdate = now
            let jobsLeft = self.jobs.count + inFlight
            let delta = jobsLeft - lastJobCount
            jobDeltaStore.append(delta: delta)
            deltas += delta
            numberOfDeltas += 1
            lastJobCount = jobsLeft
            let text =
                "Jobs left: \(ProgressOutput.number(jobsLeft)) "
                + "| Jobs in progress: \(ProgressOutput.number(inFlight)) "
                + "| Jobs processed: \(ProgressOutput.number(jobsProcessed)) "
                + "| Average job delta: \(ProgressOutput.number(deltas / numberOfDeltas)) "
                + "| Job delta (last second): \(ProgressOutput.number(jobDeltaStore.average))"
            let line = "\r\(ProgressOutput.message(text))\u{1B}[K"
            FileHandle.standardOutput.write(Data(line.utf8))
        }
        try? FileHandle.standardOutput.synchronize()
        #if canImport(Metal)
        func reportGPUProgress(pending: Int, processed: Int) {
            inFlight = pending
            jobsProcessed = processed
            showJobsLeft()
        }
        let runOnCPU: Bool
        if engine == .CPU {
            runOnCPU = true
        } else {
            let expandedOnGPU = try await self.expandOnGPU(
                arrangement: arrangement,
                kripkeStructures: kripkeStructures,
                progress: reportGPUProgress
            )
            runOnCPU = !expandedOnGPU
            if runOnCPU {
                ProgressOutput.log("GPU expansion failed; falling back to CPU execution.")
            }
        }
        #else
        if engine == .GPU {
            ProgressOutput.log("GPU engine is not supported; falling back to CPU execution.")
        }
        let runOnCPU = true
        #endif
        showJobsLeft()
        if runOnCPU {
            let workerCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
            // swiftlint:disable:next closure_body_length
            try await withThrowingTaskGroup(of: JobExpansion.self) { group in
                while !self.jobs.isEmpty || inFlight > 0 {
                    while inFlight < workerCount, let job = self.jobs.popLast() {
                        guard
                            dispatchedNodes.insert(Node(node: job.node, arrangement: job.arrangement))
                                .inserted
                        else {
                            showJobsLeft()
                            continue
                        }
                        jobsProcessed += 1
                        inFlight += 1
                        group.addTask {
                            JobExpansion(
                                job: job,
                                arrangement: arrangement,
                                kripkeStructures: kripkeStructures
                            )
                        }
                        showJobsLeft()
                    }
                    guard let result = try await group.next() else {
                        break
                    }
                    guard !result.jobs.isEmpty, !result.edges.isEmpty else {
                        fatalError("Result for source node contains no jobs or edges: \(result.sourceNode)")
                    }
                    inFlight -= 1
                    let sourceID = try await self.store.addNode(node: result.sourceNode)
                    _ = try await self.store.addEdges(node: sourceID, edges: result.edges)
                    self.jobs.append(
                        contentsOf: result.jobs.filter {
                            !dispatchedNodes.contains(Node(node: $0.node, arrangement: $0.arrangement))
                        }
                    )
                }
            }
        }
        showJobsLeft(force: true)
        FileHandle.standardOutput.write(Data("\n".utf8))
        ProgressOutput.log("Finished folding Kripke structures.")
        let structure = try await KripkeStructure(store: self.store, pageSize: 1024)
        let edgeCount = structure.edges.values.reduce(0) { $0 + $1.count }
        let totalNodeCount = kripkeStructures.reduce(0) { $0 + $1.value.nodes.count }
        let reduction = (Double(structure.nodes.count) / Double(totalNodeCount) * 100.0 - 100.0)
        let nodeReduction = abs(reduction)
            .formatted(
                .number.locale(Locale(identifier: "en_US")).precision(.fractionLength(2))
            )
        let nodeIncreased = reduction < 0 ? "Decreased" : "Increased"
        let nodeReductionPrint = reduction < 0 ? "reduction" : "increase"
        ProgressOutput.log(
            "\(nodeIncreased) total nodes from \(ProgressOutput.number(totalNodeCount)) "
                + "to \(ProgressOutput.number(structure.nodes.count)) combined nodes "
                + "(\(nodeReduction)% \(nodeReductionPrint))."
        )
        let totalEdgeCount = kripkeStructures.reduce(0) {
            $0 + $1.value.edges.reduce(0) { $0 + $1.value.count }
        }
        let edgeRawReduction = (Double(edgeCount) / Double(totalEdgeCount) * 100.0 - 100.0)
        let edgeReduction = abs(edgeRawReduction)
            .formatted(
                .number.locale(Locale(identifier: "en_US")).precision(.fractionLength(2))
            )
        let edgeIncreased = edgeRawReduction < 0 ? "Decreased" : "Increased"
        let edgeReductionPrint = edgeRawReduction < 0 ? "reduction" : "increase"
        ProgressOutput.log(
            "\(edgeIncreased) total edges from \(ProgressOutput.number(totalEdgeCount)) "
                + "to \(ProgressOutput.number(edgeCount)) combined edges "
                + "(\(edgeReduction)% \(edgeReductionPrint))."
        )
        let complexity = edgeCount - structure.nodes.count + 2
        ProgressOutput.log("Cyclomatic complexity: \(ProgressOutput.number(complexity))")
        return structure
    }

    // swiftlint:enable function_body_length cyclomatic_complexity
}

/// Add helpers for filtering edges.
extension Edge {

    /// Check whether the edge is valid from the previous state.
    @inlinable
    func hasSameGlobals(
        instance: MachineInstance,
        previousState: [MachineVariableName: SignalLiteral],
        globals: [ArrangementVariableName: SignalLiteral],
        arrangement: Arrangement
    ) -> Bool {
        let externalSignals = arrangement.externals(instance: instance)
        // swiftlint:disable:next closure_body_length
        return self.target.properties.allSatisfy {
            guard let previousExternal = externalSignals[$0.key] else {
                return true
            }
            let target = self.target
            switch target.type {
            case .read:
                switch previousExternal.mode {
                case .output:
                    guard let previousValue = previousState[$0.key] else {
                        fatalError("Failed to find previous value for key \($0.key) in previous state.")
                    }
                    return $0.value == previousValue
                default:
                    guard let reverseMapping = arrangement.reverseExternalMappings[instance.name],
                        let externalName = reverseMapping[$0.key]
                    else {
                        fatalError("Failed to find external value for key \($0.key).")
                    }
                    guard let globalValue = globals[externalName] else {
                        return true
                    }
                    return $0.value == globalValue
                }
            case .write:
                switch previousExternal.mode {
                case .input:
                    guard let previousValue = previousState[$0.key] else {
                        fatalError("Failed to find previous value for key \($0.key) in previous state.")
                    }
                    return $0.value == previousValue
                default:
                    return true
                }
            }
        }
    }
}
