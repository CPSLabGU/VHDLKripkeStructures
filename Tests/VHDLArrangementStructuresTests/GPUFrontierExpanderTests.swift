#if canImport(Metal)
import Foundation
import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines
import VHDLParsing

/// Test suite for `GPUFrontierExpander`.
@Suite
struct GPUFrontierExpanderTests {  // swiftlint:disable:this type_body_length

    // swiftlint:disable function_body_length
    /// CPU, GPU, and mixed frontier expansion share one visited table and produce the same graph.
    @Test("Small frontiers expand on the CPU with GPU parity.", arguments: [0, 2, Int.max])
    @MainActor
    func testCPUFrontierParity(cpuFrontierLimit: Int) async throws {
        let arrangement = Arrangement.pingPongQuickTimerArrangement
        let pingPong = InMemoryStore()
        let quickTimer = InMemoryStore()
        try await pingPong.load(structure: .pingPong)
        try await quickTimer.load(structure: .quickTimer)
        let components: [LLFSMInstance: any KripkeStructureStore] = [
            .pingPong(): pingPong, .quickTimer(): quickTimer,
        ]
        let input = try #require(
            try await StoreGPUInput.prepare(arrangement: arrangement, components: components)
        )
        let expander = try #require(GPUFrontierExpander(storeInput: input))
        var factors: [[UUID]] = []
        for instance in input.instances {
            let store = try #require(components[instance])
            let mapping = try #require(arrangement.reverseExternalMappings[instance.name])
            let nodes = try await store.initialNodes(after: nil, limit: .max).items.map(\.node)
                .filter { node in
                    node.properties.allSatisfy { property in
                        guard let name = mapping[property.key], arrangement.globalVariables.contains(name)
                        else {
                            return true
                        }
                        return arrangement.startState[name] == property.value
                    }
                }
            factors.append(try await store.ids(nodes: nodes).map { try #require($0) })
        }
        var keys: [UInt64] = []
        for ids in factors.lazyCartesianProduct { keys.append(try #require(input.key(ids: ids))) }
        let output = InMemoryStore()
        let sink = StoreGPUOutput(
            arrangement: arrangement,
            components: components,
            input: input,
            output: output
        )
        try await expander.exploreStreaming(
            initialKeys: keys,
            isolation: MainActor.shared,
            cpuFrontierLimit: cpuFrontierLimit
        ) { batch in
            try await sink.write(batch)
        }
        let statistics = expander.statistics
        if cpuFrontierLimit == 0 { #expect(statistics.cpuSteps == 0) }
        if cpuFrontierLimit == .max { #expect(statistics.cpuSteps == statistics.steps) }
        let expected = KripkeStructure.combinedStructure
        let initialIDs = try await output.ids(nodes: Array(expected.initialStates))
        #expect(initialIDs.allSatisfy { $0 != nil })
        try await output.makeInitial(nodes: initialIDs.compactMap { $0 })
        let actual = try await KripkeStructure(store: output, pageSize: 1)
        #expect(Set(actual.nodes) == Set(expected.nodes))
        #expect(actual.nodes.count == expected.nodes.count)
        for node in expected.nodes {
            #expect(Set(actual.edges[node] ?? []) == Set(expected.edges[node] ?? []))
        }
    }

    /// GPU output is retained until completion or a deliberately constrained cache must spill.
    @Test("GPU output dumps at completion or under cache pressure.", arguments: [1 << 20, 8])
    @MainActor
    func testStoreStreaming(cacheBudget: Int) async throws {
        let arrangement = Arrangement.pingPongArrangement
        let component = InMemoryStore()
        try await component.load(structure: .pingPongSingle)
        var input = try #require(
            try await StoreGPUInput.prepare(
                arrangement: arrangement,
                components: [.pingPong(): component]
            )
        )
        let expander = try #require(GPUFrontierExpander(storeInput: input))
        #expect(expander.instanceNodes.isEmpty)
        input.releaseShaderTables()
        #expect(input.edgeTargets.isEmpty)
        let output = try SQLiteStore()
        let initial = try await component.initialNodes(after: nil, limit: .max).items.map(\.node)
        let ids = try await component.ids(nodes: initial)
        let keys = try ids.map { id in
            let id = try #require(id)
            return try #require(input.key(ids: [id]))
        }
        let sink = StoreGPUOutput(
            arrangement: arrangement,
            components: [.pingPong(): component],
            input: input,
            output: output
        )
        var batches = 0
        var spilledBeforeCompletion = false
        var lastProcessed = 0
        var writeReasons: [StoreGPUWriteReason] = []
        var phaseTotal: Int?
        var spilledPhaseWithPending = false
        var phaseWritten = 0
        var resumptions = 0
        try await expander.exploreStreaming(
            initialKeys: keys,
            isolation: MainActor.shared,
            outputCacheBudget: cacheBudget,
            batchLimits: .sqlite,
            progress: { _, processed in lastProcessed = processed },
            beginWrite: { reason, total, pending, _ in
                if let phaseTotal { #expect(phaseWritten == phaseTotal) }
                writeReasons.append(reason)
                spilledPhaseWithPending = spilledPhaseWithPending || (reason == .cacheLimit && pending > 0)
                phaseTotal = total
                phaseWritten = 0
            },
            resumeExploration: { pending, _ in
                #expect(pending > 0)
                #expect(phaseWritten == phaseTotal)
                #expect(writeReasons.last != .final)
                resumptions += 1
            },
            sink: { batch in
                batches += 1
                phaseWritten += batch.sources.count
                spilledBeforeCompletion = spilledBeforeCompletion || batch.pendingCount > 0
                #expect(batch.sources.count <= StoreGPUBatchLimits.sqlite.sources)
                #expect(batch.targets.count <= StoreGPUBatchLimits.sqlite.targets || batch.sources.count == 1)
                try await sink.write(batch)
            }
        )
        #expect(phaseWritten == phaseTotal)
        #expect(lastProcessed > 0)
        if cacheBudget == 8 {
            #expect(batches > 1)
            #expect(spilledBeforeCompletion)
            #expect(spilledPhaseWithPending)
            #expect(resumptions > 0)
        } else {
            #expect(batches == 1)
            #expect(!spilledBeforeCompletion)
            #expect(writeReasons.count == 1)
            #expect(writeReasons.first == .final)
            #expect(resumptions == 0)
        }
        for node in initial {
            let combined = Node(
                node: CombinedNode(nodes: [node], instances: [.pingPong()]),
                arrangement: arrangement
            )
            let id = try #require(try await output.id(node: combined))
            try await output.makeInitial(node: id)
        }
        let expected = await KripkeStructure(
            arrangement: arrangement,
            kripkeStructures: [.pingPong(): .pingPongSingle],
            engine: .GPU
        )
        let actual = try await KripkeStructure(store: output, pageSize: 1)
        #expect(Set(actual.nodes) == Set(expected.nodes))
        #expect(actual.initialStates == expected.initialStates)
        for node in expected.nodes {
            #expect(Set(actual.edges[node] ?? []) == Set(expected.edges[node] ?? []))
        }
        await output.close()
    }

    // swiftlint:enable function_body_length

    /// GPU and CPU store-only construction preserve the established multi-machine graph.
    @Test("GPU store-only construction matches CPU and legacy folding.")
    func testStoreOnlyGPUParity() async throws {
        let pingPong = InMemoryStore()
        let quickTimer = try SQLiteStore()
        try await pingPong.load(structure: .pingPong)
        try await quickTimer.load(structure: .quickTimer)
        let output = try SQLiteStore()
        try await Arrangement.pingPongQuickTimerArrangement.buildKripkeStructure(
            componentStores: [.pingPong(): pingPong, .quickTimer(): quickTimer],
            into: output,
            engine: .GPU
        )
        let actual = try await KripkeStructure(store: output, pageSize: 1)
        let expected = KripkeStructure.combinedStructure
        #expect(Set(actual.nodes) == Set(expected.nodes))
        #expect(actual.initialStates == expected.initialStates)
        for node in expected.nodes {
            #expect(Set(actual.edges[node] ?? []) == Set(expected.edges[node] ?? []))
        }
        await output.close()
        await quickTimer.close()
    }

    /// Packed keys preserve each machine's local node id.
    @Test("Packed keys round-trip combined machine nodes.")
    func testPackedKeysRoundTrip() throws {
        let arrangement = Arrangement.pingPongQuickTimerArrangement
        let pingPong = KripkeStructure.pingPong
        let quickTimer = KripkeStructure.quickTimer
        let instances: [MachineInstance] = [.pingPong(), .quickTimer()]
        let structures: [MachineInstance: KripkeStructure] = [
            .pingPong(): pingPong,
            .quickTimer(): quickTimer,
        ]
        let expander = try #require(
            GPUFrontierExpander(arrangement: arrangement, kripkeStructures: structures)
        )
        let combined = CombinedNode(
            nodes: [pingPong.nodes[0], quickTimer.nodes[0]],
            instances: instances
        )
        let key = try #require(expander.key(for: combined))

        for index in instances.indices {
            let nodeID = Int((key >> UInt64(expander.shifts[index])) & expander.masks[index])
            #expect(expander.instanceNodes[index][nodeID] == combined.nodes[index])
        }

        let otherCombined = CombinedNode(
            nodes: [pingPong.nodes[1], quickTimer.nodes[0]],
            instances: instances
        )
        #expect(try #require(expander.key(for: otherCombined)) != key)
        let unknownNode = Node(
            type: .read,
            currentState: .initial,
            executeOnEntry: true,
            nextState: .initial,
            properties: [:]
        )
        let unknownCombined = CombinedNode(
            nodes: [unknownNode, quickTimer.nodes[0]],
            instances: instances
        )
        #expect(expander.key(for: unknownCombined).map { _ in true } == nil)
    }

    /// Unsupported input structures are rejected before exploration.
    @Test("GPU expander rejects missing and empty machine structures.")
    func testUnsupportedStructuresReturnNil() {
        let arrangement = Arrangement.pingPongQuickTimerArrangement
        let missingStructure = GPUFrontierExpander(
            arrangement: arrangement,
            kripkeStructures: [.pingPong(): .pingPong]
        )
        #expect(missingStructure.map(\.instances.count) == nil)

        let instance = MachineInstance.pingPong()
        let emptyStructure = KripkeStructure(nodes: [], edges: [:], initialStates: [])
        let emptyExpander = GPUFrontierExpander(
            arrangement: .pingPongArrangement,
            kripkeStructures: [instance: emptyStructure]
        )
        #expect(emptyExpander.map(\.instances.count) == nil)
    }

    /// An empty initial frontier yields an empty exploration.
    @Test("GPU exploration handles an empty initial frontier.")
    func testEmptyInitialFrontier() throws {
        let instance = MachineInstance.pingPong()
        let expander = try #require(
            GPUFrontierExpander(
                arrangement: .pingPongArrangement,
                kripkeStructures: [instance: .pingPongSingle]
            )
        )
        var progressWasReported = false
        let exploration = expander.explore(initialKeys: []) { _, _ in
            progressWasReported = true
        }

        #expect(exploration.keys.isEmpty)
        #expect(exploration.edgeCounts.isEmpty)
        #expect(exploration.edgeTargets.isEmpty)
        #expect(!progressWasReported)
    }

    /// A growing frontier retains every transition when scratch buffers expand.
    @Test("GPU exploration handles a growing frontier.")
    func testGrowingFrontier() throws {
        let first = KripkeStructure.pingPong.nodes[0]
        let successors = (0..<8)
            .map { index in
                Node(
                    type: .write,
                    currentState: first.currentState,
                    executeOnEntry: first.executeOnEntry,
                    nextState: .ping,
                    properties: first.properties.merging([.counter: .integer(value: index)]) { _, new in new }
                )
            }
        var edges = Dictionary(
            uniqueKeysWithValues: successors.map { ($0, [Edge(target: first, cost: .write)]) }
        )
        edges[first] = successors.map { Edge(target: $0, cost: .read) }
        let structure = KripkeStructure(nodes: [first] + successors, edges: edges, initialStates: [first])
        let instance = MachineInstance.pingPong()
        let expander = try #require(
            GPUFrontierExpander(
                arrangement: .pingPongArrangement,
                kripkeStructures: [instance: structure]
            )
        )
        let initialKey = try #require(expander.key(for: CombinedNode(nodes: [first], instances: [instance])))
        let exploration = expander.explore(initialKeys: [initialKey]) { _, _ in }

        try #require(exploration.keys.count == 9)
        try #require(exploration.edgeCounts.sorted() == Array(repeating: UInt32(1), count: 8) + [8])
        try #require(exploration.edgeTargets.count == 16)
        let initialIndex = try #require(exploration.keys.firstIndex(of: initialKey))
        var edgeOffset = 0
        for (index, edgeCount) in exploration.edgeCounts.enumerated() {
            let end = edgeOffset + Int(edgeCount)
            let targets = exploration.edgeTargets[edgeOffset..<end]
            if index == initialIndex {
                #expect(targets.count == 8)
                #expect(Set(targets).count == 8)
                #expect(!targets.contains(UInt32(initialIndex)))
            } else {
                #expect(Array(targets) == [UInt32(initialIndex)])
            }
            edgeOffset = end
        }
    }

    /// GPU traversal reaches a cycle once while retaining duplicate transitions.
    @Test("GPU exploration preserves duplicate cyclic edges.")
    func testExplorationPreservesDuplicateCyclicEdges() throws {
        let first = KripkeStructure.pingPong.nodes[0]
        let second = KripkeStructure.pingPong.nodes[2]
        let structure = KripkeStructure(
            nodes: [first, second],
            edges: [
                first: [
                    Edge(target: second, cost: .read),
                    Edge(target: second, cost: .read),
                ],
                second: [
                    Edge(target: first, cost: .write),
                    Edge(target: first, cost: .write),
                ],
            ],
            initialStates: [first]
        )
        let instance = MachineInstance.pingPong()
        let expander = try #require(
            GPUFrontierExpander(
                arrangement: .pingPongArrangement,
                kripkeStructures: [instance: structure]
            )
        )
        let firstCombined = CombinedNode(nodes: [first], instances: [instance])
        let secondCombined = CombinedNode(nodes: [second], instances: [instance])
        let firstKey = try #require(expander.key(for: firstCombined))
        let secondKey = try #require(expander.key(for: secondCombined))
        let exploration = expander.explore(initialKeys: [firstKey]) { _, _ in }

        #expect(Set(exploration.keys) == Set([firstKey, secondKey]))
        #expect(exploration.edgeCounts.count == 2)

        var edgeOffset = 0
        var edgesBySource: [UInt64: [UInt64]] = [:]
        for (nodeID, edgeCount) in exploration.edgeCounts.enumerated() {
            let targets = exploration.edgeTargets[edgeOffset..<(edgeOffset + Int(edgeCount))]
                .map { exploration.keys[Int($0)] }
            edgesBySource[exploration.keys[nodeID]] = targets
            edgeOffset += Int(edgeCount)
        }

        #expect(edgesBySource[firstKey] == [secondKey, secondKey])
        #expect(edgesBySource[secondKey] == [firstKey, firstKey])
    }

    /// The multi-machine GPU result matches the established combined structure.
    @Test("GPU exploration reconstructs the PingPong and QuickTimer graph.")
    func testMultiMachineExplorationMatchesExpectedGraph() throws {
        let arrangement = Arrangement.pingPongQuickTimerArrangement
        let structures: [MachineInstance: KripkeStructure] = [
            .pingPong(): .pingPong,
            .quickTimer(): .quickTimer,
        ]
        let expander = try #require(
            GPUFrontierExpander(arrangement: arrangement, kripkeStructures: structures)
        )
        let initialKeys = try initialKeys(
            expander: expander,
            arrangement: arrangement,
            structures: structures
        )
        let exploration = expander.explore(initialKeys: initialKeys) { _, _ in }
        var edgeOffset = 0
        for edgeCount in exploration.edgeCounts {
            let end = edgeOffset + Int(edgeCount)
            let targets = exploration.edgeTargets[edgeOffset..<end]
            #expect(Set(targets).count == targets.count)
            edgeOffset = end
        }
        let actual = try materialize(
            exploration: exploration,
            initialKeys: initialKeys,
            expander: expander,
            arrangement: arrangement
        )

        #expect(actual == KripkeStructure.combinedStructure)
    }

    /// Select initial combined states using the arrangement's start values.
    private func initialKeys(
        expander: GPUFrontierExpander,
        arrangement: Arrangement,
        structures: [MachineInstance: KripkeStructure]
    ) throws -> [UInt64] {
        let globals = arrangement.globalVariables
        let startState = arrangement.startState
        let scopedInitialStates = try expander.instances.map { instance throws in
            let structure = try #require(structures[instance])
            let mapping = try #require(arrangement.reverseExternalMappings[instance.name])
            return structure.initialStates
                .filter { node in
                    node.properties.allSatisfy { property in
                        guard let global = mapping[property.key], globals.contains(global) else {
                            return true
                        }
                        return startState[global] == property.value
                    }
                }
                .map { ScopedNode(instance: instance, node: $0) }
        }
        let combinedNodes = scopedInitialStates.cartesianProduct.map { CombinedNode(scopedNodes: $0) }
        return try combinedNodes.map { try #require(expander.key(for: $0)) }
    }

    /// Convert compact GPU node and edge ids to the public graph representation.
    private func materialize(
        exploration: GPUFrontierExpander.Exploration,
        initialKeys: [UInt64],
        expander: GPUFrontierExpander,
        arrangement: Arrangement
    ) throws -> KripkeStructure {
        let nodes = exploration.keys.map { key in
            let scopedNodes = expander.instances.indices.map { index in
                let nodeID = Int((key >> UInt64(expander.shifts[index])) & expander.masks[index])
                let node = expander.instanceNodes[index][nodeID]
                return ScopedNode(instance: expander.instances[index], node: node)
            }
            return Node(node: CombinedNode(scopedNodes: scopedNodes), arrangement: arrangement)
        }
        let nodesByID = Dictionary(
            uniqueKeysWithValues: nodes.enumerated().map { (UInt32($0.offset), $0.element) }
        )
        var edges: [Node: [Edge]] = [:]
        var edgeOffset = 0
        for nodeID in nodes.indices {
            let leadNodeID = Int(exploration.keys[nodeID] & expander.masks[0])
            let cost = try #require(expander.leadCosts[leadNodeID])
            let edgeCount = Int(exploration.edgeCounts[nodeID])
            let targetIDs = exploration.edgeTargets[edgeOffset..<(edgeOffset + edgeCount)]
            edges[nodes[nodeID]] = try targetIDs.map {
                Edge(target: try #require(nodesByID[$0]), cost: cost)
            }
            edgeOffset += edgeCount
        }
        let initialStates = Set(
            initialKeys.compactMap { key in
                exploration.keys.firstIndex(of: key).map { nodes[$0] }
            }
        )
        return KripkeStructure(nodes: nodes, edges: edges, initialStates: initialStates)
    }

}
#endif
