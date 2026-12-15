import Foundation
import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines

/// Direct coverage for packed store input preparation and store-backed traversal.
@Suite
struct StoreProcessorGPUInputTests {

    /// Keep lists intact while respecting both limits, including oversized individual lists.
    @Test("SQLite GPU batches bound sources and targets without splitting adjacency lists.")
    func testSQLiteBatchLimits() {
        let limits = StoreGPUBatchLimits.sqlite
        let manySources = [UInt32](repeating: 1, count: 65_536)
        var sourceOffset = 0
        var batches = 0
        manySources.withUnsafeBufferPointer { counts in
            #expect(StoreGPUBatchLimits.standard.next(from: 0, counts: counts).end == 4_096)
            while sourceOffset < counts.count {
                let batch = limits.next(from: sourceOffset, counts: counts)
                #expect(batch.end - sourceOffset <= 4_096)
                #expect(batch.targets <= 32_768)
                sourceOffset = batch.end
                batches += 1
            }
        }
        #expect(batches == 16)
        [UInt32(32_767), 1, 1].withUnsafeBufferPointer { counts in
            let first = limits.next(from: 0, counts: counts)
            #expect(first.end == 2)
            #expect(first.targets == 32_768)
            #expect(limits.next(from: first.end, counts: counts).end == 3)
        }
        [UInt32(32_769), 0].withUnsafeBufferPointer { counts in
            let first = limits.next(from: 0, counts: counts)
            #expect(first.end == 1)
            #expect(first.targets == 32_769)
            let second = limits.next(from: first.end, counts: counts)
            #expect(second.end == 2)
            #expect(second.targets == 0)
        }
    }

    /// Validate checkpoint experiments before modifying an output connection.
    @Test("GPU checkpoint profiling options accept only positive page counts.")
    func testCheckpointProfileOptions() async throws {
        let defaults = try StoreGPUProfileOptions(environment: [:])
        #expect(!defaults.enabled)
        #expect(defaults.walAutoCheckpointPages == nil)
        let enabled = try StoreGPUProfileOptions(environment: [
            "VHDL_KRIPKE_PROFILE": "1",
            "VHDL_KRIPKE_WAL_AUTOCHECKPOINT_PAGES": "8192",
        ])
        #expect(enabled.enabled)
        #expect(enabled.walAutoCheckpointPages == 8192)
        for value in ["", "0", "-1", "invalid", "2147483648"] {
            #expect(throws: StorageError.self) {
                try StoreGPUProfileOptions(environment: ["VHDL_KRIPKE_WAL_AUTOCHECKPOINT_PAGES": value])
            }
        }
        let output = try SQLiteStore()
        let other = try SQLiteStore()
        let otherSettings = try await other.walCheckpointSettings()
        try await enabled.apply(to: output)
        #expect(try await output.walCheckpointSettings().pages == 8192)
        #expect(try await other.walCheckpointSettings().pages == otherSettings.pages)
        try await defaults.apply(to: output)
        #expect(try await output.walCheckpointSettings().pages == 8192)
        await #expect(throws: StorageError.self) { try await enabled.apply(to: InMemoryStore()) }
        await output.close()
        await other.close()
    }

    /// Verify estimates for known and evolving totals.
    @Test("Progress estimates handle unknown rates and changing totals.")
    func testProgressEstimates() {
        let estimate = ProgressEstimate(now: 10, count: 0)
        #expect(estimate.description(done: 0, total: 100, now: 10) == "0.0%, ETA: --")
        #expect(estimate.description(done: 25, total: 100, now: 20) == "25.0%, ETA: 30s")
        #expect(estimate.description(done: 50, total: 100, now: 80) == "50.0%, ETA: 1m 10s")
        #expect(estimate.description(done: 100, total: 100, now: 80) == "100.0%, ETA: 0s")
        #expect(estimate.description(done: 0, total: 0, now: 10) == "100.0%, ETA: 0s")
        #expect(
            estimate.description(done: 25, total: 100, now: 20, totalIsFinal: false)
                == "25.0% of discovered, ETA: --"
        )
        let resumed = ProgressEstimate(now: 20, count: 25)
        #expect(resumed.description(done: 50, total: 100, now: 30) == "50.0%, ETA: 20s")
    }

    /// Estimate each fixed-size write independently and distinguish flush reasons.
    @Test("GPU write progress estimates the current flush and explains what happens next.")
    func testWriteProgress() {
        let date = Date(timeIntervalSince1970: 0)
        var progress = StoreWriteProgress(total: 100, now: 10)
        #expect(
            progress.description(now: 10, date: date)
                == ProgressOutput.message("Nodes written: 0/100 (0.0%, ETA: --)", date: date)
        )
        progress.record(sources: 25)
        #expect(
            progress.description(now: 20, date: date)
                == ProgressOutput.message("Nodes written: 25/100 (25.0%, ETA: 30s)", date: date)
        )
        progress.record(sources: 75)
        #expect(
            progress.description(now: 30, date: date)
                == ProgressOutput.message("Nodes written: 100/100 (100.0%, ETA: 0s)", date: date)
        )

        let next = StoreWriteProgress(total: 50, now: 100)
        #expect(
            next.description(now: 100, date: date)
                == ProgressOutput.message("Nodes written: 0/50 (0.0%, ETA: --)", date: date)
        )
        #expect(StoreGPUWriteReason.memoryPressure.description(pending: 992).contains("memory pressure"))
        #expect(StoreGPUWriteReason.memoryPressure.description(pending: 992).contains("resume"))
        #expect(
            StoreGPUWriteReason.cacheLimit.description(pending: 0).contains("No nodes are currently pending")
        )
        #expect(StoreGPUWriteReason.final.description(pending: 0).contains("Exploration complete"))
    }

    /// Create a component graph whose initial state's outgoing edges disagree on cost.
    private func inconsistentCostStructure() throws -> KripkeStructure {
        let structure = KripkeStructure.pingPong
        let source = try #require(structure.nodes.first)
        let targets = Array(structure.nodes.filter { $0 != source }.prefix(2))
        try #require(targets.count == 2)
        let energy = ScientificQuantity(coefficient: 0, exponent: 0)
        let edges = [
            Edge(
                target: targets[0],
                cost: Cost(time: ScientificQuantity(coefficient: 1, exponent: 0), energy: energy)
            ),
            Edge(
                target: targets[1],
                cost: Cost(time: ScientificQuantity(coefficient: 2, exponent: 0), energy: energy)
            ),
        ]
        return KripkeStructure(
            nodes: structure.nodes,
            edges: [source: edges],
            initialStates: [source]
        )
    }

    /// Preparation builds aligned shader tables and rejects malformed packed keys.
    @Test("Store GPU input encodes aligned tables and validates packed keys.")
    func testStoreGPUInputTablesAndKeys() async throws {
        let component = InMemoryStore()
        try await component.load(structure: .pingPong)
        let arrangement = Arrangement.pingPongArrangement
        let input = try #require(
            try await StoreGPUInput.prepare(
                arrangement: arrangement,
                components: [.pingPong(): component]
            )
        )

        #expect(input.instances == [.pingPong()])
        #expect(input.nodeIDs[0].count == KripkeStructure.pingPong.nodes.count)
        #expect(input.edgeStarts.count == input.nodeIDs[0].count)
        #expect(input.edgeCounts.count == input.nodeIDs[0].count)
        #expect(input.edgeTargets.count == input.edgeStatic.count)
        #expect(input.edgeTargets.count == input.constraintStarts.count)
        #expect(input.edgeTargets.count == input.constraintCounts.count)
        #expect(input.constraintGlobals.count == input.constraintValues.count)
        #expect(input.contributionKinds.count == input.nodeIDs[0].count * input.globalCount)
        #expect(input.contributionValues.count == input.contributionKinds.count)
        #expect(input.maxEdges == max(1, input.edgeCounts.map(Int.init).max() ?? 0))
        #expect(input.edgeStatic.allSatisfy { $0 <= 1 })
        #expect(input.contributionKinds.allSatisfy { $0 <= 2 })

        for id in input.nodeIDs[0] {
            let key = try #require(input.key(ids: [id]))
            #expect(try input.ids(key: key) == [id])
        }
        #expect(input.key(ids: [UUID()]) == nil)

        let singleNodeStore = InMemoryStore()
        let singleNode = try #require(KripkeStructure.pingPong.nodes.first)
        try await singleNodeStore.load(
            structure: KripkeStructure(nodes: [singleNode], edges: [:], initialStates: [])
        )
        let singleNodeInput = try #require(
            try await StoreGPUInput.prepare(
                arrangement: arrangement,
                components: [.pingPong(): singleNodeStore]
            )
        )
        let invalidLocalIndex = UInt64(singleNodeInput.masks[0]) << UInt64(singleNodeInput.shifts[0])
        #expect(throws: (any Error).self) { try singleNodeInput.ids(key: invalidLocalIndex) }
    }

    /// Preparation returns nil for empty component stores and reports missing stores.
    @Test("Store GPU input handles empty and missing component stores.")
    func testStoreGPUInputUnsupportedStores() async throws {
        let arrangement = Arrangement.pingPongArrangement
        let empty = InMemoryStore()
        #expect(
            try await StoreGPUInput.prepare(
                arrangement: arrangement,
                components: [.pingPong(): empty]
            ) == nil
        )
        await #expect(throws: (any Error).self) {
            try await StoreGPUInput.prepare(arrangement: arrangement, components: [:])
        }
    }

    /// Releasing staging memory keeps packed-key decoding metadata intact.
    @Test("GPU shader tables can be released without losing key metadata.")
    func testReleaseShaderTables() async throws {
        let component = InMemoryStore()
        try await component.load(structure: .pingPong)
        var input = try #require(
            try await StoreGPUInput.prepare(
                arrangement: .pingPongArrangement,
                components: [.pingPong(): component]
            )
        )
        let id = try #require(input.nodeIDs[0].first)

        input.releaseShaderTables()

        #expect(input.nodeBase.isEmpty)
        #expect(input.edgeStarts.isEmpty)
        #expect(input.edgeCounts.isEmpty)
        #expect(input.edgeTargets.isEmpty)
        #expect(input.edgeStatic.isEmpty)
        #expect(input.constraintStarts.isEmpty)
        #expect(input.constraintCounts.isEmpty)
        #expect(input.constraintGlobals.isEmpty)
        #expect(input.constraintValues.isEmpty)
        #expect(input.contributionKinds.isEmpty)
        #expect(input.contributionValues.isEmpty)
        let key = try #require(input.key(ids: [id]))
        #expect(try input.ids(key: key) == [id])
    }

    /// GPU preparation rejects component sources whose transitions do not share one cost.
    @Test("Store GPU input rejects inconsistent component transition costs.")
    func testGPUInputRejectsInconsistentCosts() async throws {
        let component = InMemoryStore()
        try await component.load(structure: try self.inconsistentCostStructure())

        await #expect(throws: (any Error).self) {
            try await StoreGPUInput.prepare(
                arrangement: .pingPongArrangement,
                components: [.pingPong(): component]
            )
        }
    }

    /// Combined-node decoding validates arity before reading component payloads.
    @Test("Store processor rejects combined jobs with the wrong component count.")
    func testCombinedNodeRejectsWrongComponentCount() async {
        await #expect(throws: (any Error).self) {
            try await StoreJobProcessor<InMemoryStore>
                .combinedNode(
                    ids: [],
                    instances: [.pingPong()],
                    components: [:]
                )
        }
    }

    /// CPU traversal reports a component state that has no outgoing transitions.
    @Test("Store processor rejects a component state without successors.")
    func testStoreProcessorRejectsNoSuccessors() async throws {
        let node = try #require(KripkeStructure.pingPong.nodes.first)
        let component = InMemoryStore()
        try await component.load(
            structure: KripkeStructure(nodes: [node], edges: [:], initialStates: [node])
        )
        let processor = StoreJobProcessor(
            arrangement: Arrangement.pingPongArrangement,
            components: [.pingPong(): component],
            output: InMemoryStore()
        )

        await #expect(throws: (any Error).self) { try await processor.run(engine: .CPU) }
    }

    /// CPU expansion enforces the same common-cost rule as GPU preparation.
    @Test("Store processor rejects inconsistent component transition costs.")
    func testStoreProcessorRejectsInconsistentCosts() async throws {
        let component = InMemoryStore()
        try await component.load(structure: try self.inconsistentCostStructure())
        let processor = StoreJobProcessor(
            arrangement: Arrangement.pingPongArrangement,
            components: [.pingPong(): component],
            output: InMemoryStore()
        )

        await #expect(throws: (any Error).self) { try await processor.run(engine: .CPU) }
    }
}
