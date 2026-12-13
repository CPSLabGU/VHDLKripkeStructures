import Foundation
import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines

/// Owns copies of packed tables for the duration of a test.
private final class PackedTables {
    /// Allocations released when the tables are deallocated.
    private var allocations: [UnsafeMutableRawPointer] = []

    /// Copy an array into owned memory.
    func copy<Element>(_ values: [Element]) -> UnsafeMutablePointer<Element> {
        let pointer = UnsafeMutablePointer<Element>.allocate(capacity: max(1, values.count))
        pointer.initialize(from: values, count: values.count)
        self.allocations.append(UnsafeMutableRawPointer(pointer))
        return pointer
    }

    /// Allocate owned memory filled with a value.
    func buffer<Element>(_ count: Int, _ value: Element) -> UnsafeMutablePointer<Element> {
        self.copy(Array(repeating: value, count: count))
    }

    deinit {
        self.allocations.forEach { $0.deallocate() }
    }
}

/// Tests for the CPU equivalents of the GPU frontier kernels.
@Suite
struct FrontierKernelsTests {

    /// Deduplication assigns ids in first-seen order and resolves probe collisions.
    @Test("CPU deduplication assigns stable ids across colliding probes.")
    func testDeduplicate() {
        let tables = PackedTables()
        let keys: [UInt64] = [5, 9, 5, 13, 9, 13]
        let candidates = tables.copy(keys)
        let destinations = tables.buffer(keys.count, UInt32(0))
        let tableIDs = tables.buffer(4, FrontierKernels.empty)
        let tableKeys = tables.buffer(4, UInt64(0))
        let nodeKeys = tables.buffer(4, UInt64(0))
        var table = FrontierVisitedTable(
            ids: tableIDs,
            keys: tableKeys,
            mask: 3,
            nodeKeys: nodeKeys,
            nodeCount: 0
        )
        FrontierKernels.deduplicate(
            candidates: candidates,
            count: keys.count,
            destinations: destinations,
            table: &table
        )
        #expect(table.nodeCount == 3)
        #expect((0..<keys.count).map { destinations[$0] } == [0, 1, 0, 2, 1, 2])
        #expect((0..<3).map { nodeKeys[$0] } == [5, 9, 13])
        #expect((0..<4).filter { tableIDs[$0] != FrontierKernels.empty }.count == 3)
    }

    /// Exploring with only CPU kernels reproduces the established multi-machine graph.
    @Test("CPU frontier kernels reproduce the PingPong and QuickTimer graph.")
    func testCPUExploration() async throws {  // swiftlint:disable:this function_body_length
        let pingPong = InMemoryStore()
        let quickTimer = InMemoryStore()
        try await pingPong.load(structure: .pingPong)
        try await quickTimer.load(structure: .quickTimer)
        let components: [LLFSMInstance: any KripkeStructureStore] = [
            .pingPong(): pingPong, .quickTimer(): quickTimer,
        ]
        let arrangement = Arrangement.pingPongQuickTimerArrangement
        let input = try #require(
            try await StoreGPUInput.prepare(arrangement: arrangement, components: components)
        )
        let tables = PackedTables()
        let kernels = FrontierKernels(
            instanceCount: input.instances.count,
            globalCount: input.globalCount,
            maxEdges: input.maxEdges,
            shifts: tables.copy(input.shifts),
            masks: tables.copy(input.masks),
            nodeBase: tables.copy(input.nodeBase),
            edgeStarts: tables.copy(input.edgeStarts),
            edgeCounts: tables.copy(input.edgeCounts),
            edgeTargets: tables.copy(input.edgeTargets),
            edgeStatic: tables.copy(input.edgeStatic),
            constraintStarts: tables.copy(input.constraintStarts),
            constraintCounts: tables.copy(input.constraintCounts),
            constraintGlobals: tables.copy(input.constraintGlobals),
            constraintValues: tables.copy(input.constraintValues),
            contributionKinds: tables.copy(input.contributionKinds),
            contributionValues: tables.copy(input.contributionValues)
        )
        let initial = try await self.initialKeys(
            input: input,
            arrangement: arrangement,
            components: components
        )
        let capacity = 1 << 12
        let nodeKeys = tables.buffer(capacity, UInt64(0))
        let tableIDs = tables.buffer(capacity * 2, FrontierKernels.empty)
        let tableKeys = tables.buffer(capacity * 2, UInt64(0))
        var table = FrontierVisitedTable(
            ids: tableIDs,
            keys: tableKeys,
            mask: UInt32(capacity * 2 - 1),
            nodeKeys: nodeKeys,
            nodeCount: 0
        )
        func deduplicate(_ candidates: UnsafePointer<UInt64>, _ count: Int) -> UnsafeMutablePointer<UInt32> {
            let destinations = tables.buffer(count, UInt32(0))
            FrontierKernels.deduplicate(
                candidates: candidates,
                count: count,
                destinations: destinations,
                table: &table
            )
            return destinations
        }
        _ = deduplicate(tables.copy(initial), initial.count)
        let output = InMemoryStore()
        let sink = StoreGPUOutput(
            arrangement: arrangement,
            components: components,
            input: input,
            output: output
        )
        var processed = 0
        while processed < Int(table.nodeCount) {
            let chunk = Int(table.nodeCount) - processed
            let scratch = tables.buffer(chunk * input.instances.count * input.maxEdges, UInt32(0))
            let counts = tables.buffer(chunk * input.instances.count, UInt32(0))
            let totals = tables.buffer(chunk, UInt32(0))
            let flags = kernels.count(
                keys: nodeKeys + processed,
                count: chunk,
                scratch: scratch,
                counts: counts,
                totals: totals
            )
            try #require(flags == 0)
            let cumulative = (0..<chunk).reduce(0) { $0 + Int(totals[$1]) }
            let candidates = tables.buffer(cumulative, UInt64(0))
            let written = kernels.generate(
                sources: 0..<chunk,
                totals: totals,
                counts: counts,
                scratch: scratch,
                candidates: candidates
            )
            try #require(written == cumulative)
            let destinations = deduplicate(candidates, cumulative)
            try #require(Int(table.nodeCount) <= capacity)
            try await sink.write(
                StoreGPUBatch(
                    sources: (processed..<(processed + chunk)).map { nodeKeys[$0] },
                    counts: (0..<chunk).map { totals[$0] },
                    targets: (0..<cumulative).map { nodeKeys[Int(destinations[$0])] }
                )
            )
            processed += chunk
        }
        let expected = KripkeStructure.combinedStructure
        let initialIDs = try await output.ids(nodes: Array(expected.initialStates))
        #expect(initialIDs.allSatisfy { $0 != nil })
        try await output.makeInitial(nodes: initialIDs.compactMap { $0 })
        let actual = try await KripkeStructure(store: output, pageSize: 1)
        #expect(Set(actual.nodes) == Set(expected.nodes))
        #expect(actual.nodes.count == expected.nodes.count)
        #expect(actual.initialStates == expected.initialStates)
        for node in expected.nodes {
            #expect(Set(actual.edges[node] ?? []) == Set(expected.edges[node] ?? []))
        }
    }

    /// Select initial combined keys using the arrangement's start values.
    private func initialKeys(
        input: StoreGPUInput,
        arrangement: Arrangement,
        components: [LLFSMInstance: any KripkeStructureStore]
    ) async throws -> [UInt64] {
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
        for ids in factors.lazyCartesianProduct {
            keys.append(try #require(input.key(ids: ids)))
        }
        return keys
    }
}
