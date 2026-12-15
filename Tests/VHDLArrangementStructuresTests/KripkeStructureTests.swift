import Foundation
import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines
import VHDLParsing

// Keep the full integration matrix together with the graph fixtures it verifies.
// swiftlint:disable file_length

/// Integration tests for constructing Kripke structures from machine arrangements.
@Suite
struct KripkeStructureTests {  // swiftlint:disable:this type_body_length

    /// Compare graph contents without requiring an order for outgoing edges.
    private func expectSameGraph(_ actual: KripkeStructure, _ expected: KripkeStructure) {
        #expect(Set(actual.nodes) == Set(expected.nodes))
        #expect(actual.initialStates == expected.initialStates)
        #expect(Set(actual.edges.keys) == Set(expected.edges.keys))
        for (source, expectedEdges) in expected.edges {
            let actualEdges = actual.edges[source] ?? []
            #expect(
                Dictionary(grouping: actualEdges, by: \.self).mapValues(\.count)
                    == Dictionary(grouping: expectedEdges, by: \.self).mapValues(\.count)
            )
        }
    }

    /// Test kripke structure is created for simple arrangements.
    @Test("Kripke structures can be created for arrangements with a single machine.")
    func testSingleMachineArrangement() async {
        let originalStructure = KripkeStructure.pingPongSingle
        let expected = await KripkeStructure(
            arrangement: .pingPongArrangement,
            kripkeStructures: [.pingPong(): originalStructure],
            engine: .default
        )
        let nodes = originalStructure.nodes.map(\.toPingPongNode)
        let initialStates = Set(originalStructure.initialStates.map(\.toPingPongNode))
        let edges = originalStructure.edges.map {
            ($0.key.toPingPongNode, $0.value.map(\.toPingPongEdge))
        }
        let actual = KripkeStructure(
            nodes: nodes,
            edges: Dictionary(uniqueKeysWithValues: edges),
            initialStates: initialStates
        )
        expectSameGraph(actual, expected)
    }

    /// Test kripke structure with multiple machines.
    @Test("Kripke structures can be created for arrangements with multiple machines.")
    func testMultipleMachineArrangement() async {
        let actual = await KripkeStructure(
            arrangement: .pingPongQuickTimerArrangement,
            kripkeStructures: [.pingPong(): .pingPong, .quickTimer(): .quickTimer],
            engine: .default
        )
        let expected = KripkeStructure.combinedStructure
        expectSameGraph(actual, expected)
    }

    /// Verify CPU traversal preserves the established multi-machine graph.
    @Test("CPU traversal preserves the multi-machine graph.")
    func testCPUMultipleMachineArrangement() async {
        let actual = await KripkeStructure(
            arrangement: .pingPongQuickTimerArrangement,
            kripkeStructures: [.pingPong(): .pingPong, .quickTimer(): .quickTimer],
            engine: .CPU
        )
        expectSameGraph(actual, .combinedStructure)
    }

    /// The caller-provided store path produces the same graph as the default in-memory path.
    @Test("Injected stores preserve arrangement graph results.")
    func testInjectedStoreArrangement() async throws {
        let engines: [Engine] = Engine.default == .CPU ? [.CPU] : [.CPU, .default]
        for engine in engines {
            let store = InMemoryStore()
            let actual = try await KripkeStructure(
                arrangement: .pingPongQuickTimerArrangement,
                kripkeStructures: [.pingPong(): .pingPong, .quickTimer(): .quickTimer],
                engine: engine,
                store: store
            )
            expectSameGraph(actual, .combinedStructure)
            let stored = try await KripkeStructure(store: store)
            #expect(stored == actual)
        }
    }

    /// Verify SQLite-backed traversal and materialization preserve the arrangement graph.
    @Test("SQLite stores preserve arrangement graph results.")
    func testSQLiteStoreArrangement() async throws {
        let engines: [Engine] = Engine.default == .CPU ? [.CPU] : [.CPU, .default]
        for engine in engines {
            let store = try SQLiteStore()
            let actual = try await KripkeStructure(
                arrangement: .pingPongQuickTimerArrangement,
                kripkeStructures: [.pingPong(): .pingPong, .quickTimer(): .quickTimer],
                engine: engine,
                store: store
            )
            expectSameGraph(actual, .combinedStructure)
            let stored = try await KripkeStructure(store: store, pageSize: 1)
            expectSameGraph(stored, actual)
            await store.close()
        }
    }

    /// Verify native CPU folding never enumerates whole graphs or reads back the output.
    @Test("Native store folding performs only component point reads and output mutations.")
    func testStoreOnlyAccessBoundaries() async throws {
        let pingPong = InMemoryStore()
        let quickTimer = InMemoryStore()
        let output = InMemoryStore()
        try await pingPong.load(structure: .pingPong)
        try await quickTimer.load(structure: .quickTimer)
        try await Arrangement.pingPongQuickTimerArrangement.buildKripkeStructure(
            componentStores: [
                .pingPong(): StoreOnlyTestStore(backing: pingPong, isInput: true),
                .quickTimer(): StoreOnlyTestStore(backing: quickTimer, isInput: true),
            ],
            into: StoreOnlyTestStore(backing: output, isInput: false),
            engine: .CPU
        )
        expectSameGraph(try await KripkeStructure(store: output, pageSize: 1), .combinedStructure)
    }

    /// Verify cancellation before construction cannot clear the destination graph.
    @Test("Cancelled native store folding preserves the destination before starting.")
    @MainActor
    func testStoreOnlyCancellation() async throws {
        let component = InMemoryStore()
        let output = InMemoryStore()
        try await component.load(structure: .pingPong)
        let node = KripkeStructure.pingPong.nodes[0]
        let id = try await output.addNode(node: node)
        let task = Task { @MainActor in
            try await Arrangement.pingPongArrangement.buildKripkeStructure(
                componentStores: [.pingPong(): component],
                into: output,
                engine: .CPU
            )
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await output.id(node: node) == id)
    }

    /// Packed-output capacity respects available memory, buffer limits, and replacement allocation peaks.
    @Test("GPU output cache grows within device resource limits.")
    func testStoreGPUCacheCapacity() {
        let empty = StoreGPUCacheCapacity()
        #expect(
            empty.growing(sources: 2, targets: 4, availableBytes: 24, maxBufferLength: 64)
                == StoreGPUCacheCapacity(sources: 2, targets: 4)
        )
        #expect(empty.growing(sources: 2, targets: 4, availableBytes: 23, maxBufferLength: 64) == nil)
        let allocated = StoreGPUCacheCapacity(sources: 2, targets: 4)
        #expect(
            allocated.growing(sources: 2, targets: 4, availableBytes: 0, maxBufferLength: 64) == allocated
        )
        #expect(
            allocated.growing(sources: 3, targets: 5, availableBytes: 48, maxBufferLength: 64)
                == StoreGPUCacheCapacity(sources: 4, targets: 8)
        )
        #expect(allocated.growing(sources: 3, targets: 5, availableBytes: 47, maxBufferLength: 64) == nil)
        #expect(empty.growing(sources: 17, targets: 1, availableBytes: 1024, maxBufferLength: 64) == nil)
        #expect(empty.growing(sources: -1, targets: 1, availableBytes: 1024, maxBufferLength: 64) == nil)
        let large = StoreGPUCacheCapacity(sources: Int.max / 8, targets: Int.max / 8)
        #expect(
            large.growing(
                sources: Int.max / 4,
                targets: Int.max / 4,
                availableBytes: Int.max,
                maxBufferLength: Int.max
            ) == nil
        )
        #expect(
            large.growing(
                sources: Int.max / 4,
                targets: Int.max / 8,
                availableBytes: Int.max,
                maxBufferLength: Int.max
            ) != nil
        )
    }

    /// Verify a stored graph can be materialized a page at a time.
    @Test("Store-only CPU construction matches the legacy graph and leaves inputs unchanged.")
    func testStoreOnlyCPUArrangement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pingPong = InMemoryStore()
        let quickTimer = try SQLiteStore()
        try await pingPong.load(structure: .pingPong)
        try await quickTimer.load(structure: .quickTimer)
        let fileURL = directory.appendingPathComponent("combined.sqlite")
        let output = try SQLiteStore(fileURL: fileURL)
        let arrangement = Arrangement.pingPongQuickTimerArrangement
        try await arrangement.buildKripkeStructure(
            componentStores: [.pingPong(): pingPong, .quickTimer(): quickTimer],
            into: output,
            engine: .CPU
        )
        let actual = try await KripkeStructure(store: output, pageSize: 1)
        expectSameGraph(actual, .combinedStructure)
        expectSameGraph(try await KripkeStructure(store: pingPong, pageSize: 1), .pingPong)
        expectSameGraph(try await KripkeStructure(store: quickTimer, pageSize: 1), .quickTimer)
        await output.close()
        let reopened = try SQLiteStore(fileURL: fileURL, reset: false)
        expectSameGraph(try await KripkeStructure(store: reopened, pageSize: 1), .combinedStructure)
        await reopened.close()
        await quickTimer.close()
    }

    /// Multiple initial states and cyclic duplicate transitions preserve legacy folding results.
    @Test("Native store folding preserves multiple initials and duplicate cycles.")
    func testStoreOnlyMultipleInitials() async throws {
        let original = KripkeStructure.pingPong
        let graph = KripkeStructure(
            nodes: original.nodes,
            edges: original.edges.mapValues { $0 + $0 },
            initialStates: [original.nodes[0], original.nodes[4]]
        )
        let component = InMemoryStore()
        try await component.load(structure: graph)
        let output = InMemoryStore()
        try await Arrangement.pingPongArrangement.buildKripkeStructure(
            componentStores: [.pingPong(): component],
            into: output,
            engine: .CPU
        )
        let expected = await KripkeStructure(
            arrangement: .pingPongArrangement,
            kripkeStructures: [.pingPong(): graph],
            engine: .CPU
        )
        expectSameGraph(try await KripkeStructure(store: output, pageSize: 1), expected)
    }

    /// Verify the store-only builder handles empty initials and checks inputs before resetting output.
    @Test("GPU output writes consecutive complete batches and rejects malformed counts.")
    func testStoreGPUOutputBatches() async throws {  // swiftlint:disable:this function_body_length
        let component = try SQLiteStore()
        let graph = KripkeStructure.pingPong
        try await component.load(structure: graph)
        let arrangement = Arrangement.pingPongArrangement
        let prepared = try #require(
            try await StoreGPUInput.prepare(
                arrangement: arrangement,
                components: [.pingPong(): component],
                profile: true
            )
        )
        let preparation = try #require(prepared.preparationProfile)
        #expect(preparation.sources == graph.nodes.count)
        #expect(preparation.edges == graph.edges.values.reduce(0) { $0 + $1.count })
        #expect(preparation.description.contains("SQLite decoding"))
        let output = try SQLiteStore()
        let sink = StoreGPUOutput(
            arrangement: arrangement,
            components: [.pingPong(): component],
            input: prepared,
            output: output,
            profile: true
        )
        let scoped = Dictionary(
            uniqueKeysWithValues: graph.nodes.map {
                (
                    $0,
                    Node(node: CombinedNode(nodes: [$0], instances: [.pingPong()]), arrangement: arrangement)
                )
            }
        )
        var replay: StoreGPUBatch?
        for node in graph.nodes {
            let id = try #require(try await component.id(node: node))
            let key = try #require(prepared.key(ids: [id]))
            let edges = graph.edges[node] ?? []
            let targets = try await component.ids(nodes: edges.map(\.target))
            let targetKeys = try targets.map { id in
                let id = try #require(id)
                return try #require(prepared.key(ids: [id]))
            }
            let batch = StoreGPUBatch(sources: [key], counts: [UInt32(edges.count)], targets: targetKeys)
            replay = replay ?? batch
            try await sink.write(batch)
        }
        await component.close()
        try await sink.write(try #require(replay))
        let profile = try #require(await sink.profile)
        #expect(profile.batches == graph.nodes.count + 1)
        #expect(profile.sources == graph.nodes.count + 1)
        #expect(profile.incoming > 0)
        #expect(profile.edges == graph.edges.values.reduce(0) { $0 + $1.count } + (replay?.targets.count ?? 0))
        #expect(profile.sqliteWaitSeconds >= profile.transactionSeconds)
        #expect(profile.description.contains("attempted edges"))
        #expect(profile.description.contains("transaction overhead"))
        #expect(profile.description.contains("BEGIN"))
        #expect(profile.description.contains("COMMIT"))
        let initialNodes = graph.initialStates.compactMap { scoped[$0] }
        let initialIDs = try await output.ids(nodes: initialNodes)
        try await output.makeInitial(nodes: initialIDs.compactMap { $0 })
        var expectedEdges: [Node: [Edge]] = [:]
        for node in graph.nodes {
            let source = try #require(scoped[node])
            expectedEdges[source] = try (graph.edges[node] ?? [])
                .map { edge in
                    let target = try #require(scoped[edge.target])
                    return Edge(target: target, cost: edge.cost)
                }
        }
        let expected = KripkeStructure(
            nodes: Array(scoped.values),
            edges: expectedEdges,
            initialStates: Set(initialNodes)
        )
        expectSameGraph(try await KripkeStructure(store: output, pageSize: 1), expected)
        let before = try await output.nodes(after: nil, limit: .max).items.count
        await #expect(throws: (any Error).self) {
            try await sink.write(StoreGPUBatch(sources: [], counts: [], targets: [0]))
        }
        #expect(await sink.profile?.sources == profile.sources)
        #expect(try await output.nodes(after: nil, limit: .max).items.count == before)
        await output.close()
    }

    /// Verify the store-only builder handles empty initials and checks inputs before resetting output.
    @Test("GPU store preparation round-trips UUID keys without materializing component graphs.")
    func testStoreGPUInput() async throws {
        let component = InMemoryStore()
        try await component.load(structure: .pingPong)
        let prepared = try #require(
            try await StoreGPUInput.prepare(
                arrangement: .pingPongArrangement,
                components: [.pingPong(): component]
            )
        )
        #expect(prepared.nodeIDs.count == 1)
        #expect(prepared.nodeIDs[0].count == KripkeStructure.pingPong.nodes.count)
        #expect(
            prepared.edgeTargets.count == KripkeStructure.pingPong.edges.values.reduce(0) { $0 + $1.count }
        )
        for id in prepared.nodeIDs[0] {
            let key = try #require(prepared.key(ids: [id]))
            #expect(try prepared.ids(key: key) == [id])
        }
        #expect(prepared.key(ids: [UUID()]) == nil)
    }

    /// The SQLite raw-payload preparation path must encode the same adjacency as the generic path.
    @Test("SQLite GPU preparation matches generic store preparation.")
    func testSQLiteStoreGPUInput() async throws {
        let memory = InMemoryStore()
        let sqlite = try SQLiteStore()
        try await memory.load(structure: .pingPong)
        try await sqlite.load(structure: .pingPong)
        func adjacency(_ store: any KripkeStructureStore) async throws -> [Node: Set<Node>] {
            let input = try #require(
                try await StoreGPUInput.prepare(
                    arrangement: .pingPongArrangement,
                    components: [.pingPong(): store]
                )
            )
            let nodes = try await store.nodes(ids: input.nodeIDs[0]).map(\.node)
            var result: [Node: Set<Node>] = [:]
            for (index, node) in nodes.enumerated() {
                let start = Int(input.edgeStarts[index])
                let targets = input.edgeTargets[start..<start + Int(input.edgeCounts[index])]
                result[node] = Set(targets.map { nodes[Int($0)] })
            }
            return result
        }
        let expected = try await adjacency(memory)
        #expect(!expected.isEmpty)
        #expect(try await adjacency(sqlite) == expected)
        await sqlite.close()
    }

    /// Verify the store-only builder handles empty initials and checks inputs before resetting output.
    @Test("Store-only construction handles empty initials and missing component stores.")
    func testStoreOnlyEmptyAndMissingComponents() async throws {
        let component = InMemoryStore()
        let graph = KripkeStructure.pingPong
        try await component.load(
            structure: KripkeStructure(nodes: graph.nodes, edges: graph.edges, initialStates: [])
        )
        let output = InMemoryStore()
        let previousID = try await output.addNode(node: graph.nodes[0])
        await #expect(throws: (any Error).self) {
            try await Arrangement.pingPongArrangement.buildKripkeStructure(
                componentStores: [:],
                into: output,
                engine: .CPU
            )
        }
        #expect(try await output.id(node: graph.nodes[0]) == previousID)
        try await Arrangement.pingPongArrangement.buildKripkeStructure(
            componentStores: [.pingPong(): component],
            into: output,
            engine: .CPU
        )
        #expect(try await output.nodes(after: nil, limit: 1).items.isEmpty)
    }

    /// Verify a stored graph can be materialized a page at a time.
    @Test("Kripke structures can be loaded from a store.")
    func testKripkeStructureFromStore() async throws {
        let store = InMemoryStore()
        let first = Node(
            type: .read,
            currentState: .initial,
            executeOnEntry: true,
            nextState: .initial,
            properties: [.x: .bit(value: .low)]
        )
        let second = Node(
            type: .write,
            currentState: .ping,
            executeOnEntry: true,
            nextState: .pong,
            properties: [.x: .bit(value: .high)]
        )
        let edge = Edge(target: second, cost: .read)
        let ids = try await store.addNodesAndEdges(nodes: [first, second], edges: [[edge], []]).map(\.id)
        try await store.makeInitial(node: ids[0])
        let edges = try await store.edges(node: ids[0]).edges
            .map {
                Edge(target: $0.target.node, cost: $0.cost)
            }
        #expect(edges == [edge])
        #expect(try await store.isInitial(node: ids[0]))

        let actual = try await KripkeStructure(store: store, pageSize: 1)

        #expect(Set(actual.nodes) == Set([first, second]))
        #expect(actual.edges[first] == [edge])
        #expect(actual.initialStates == [first])
    }

    /// Verify empty stores materialize to empty structures and invalid page sizes throw.
    @Test("Empty stores materialize to empty structures.")
    func testEmptyStoreMaterialization() async throws {
        let store = InMemoryStore()
        let structure = try await KripkeStructure(store: store)
        #expect(structure.nodes.isEmpty)
        #expect(structure.edges.isEmpty)
        #expect(structure.initialStates.isEmpty)
        await #expect(throws: (any Error).self) {
            try await KripkeStructure(store: store, pageSize: 0)
        }
    }

    /// Check multiple and empty initial-state sets during CPU construction.
    @Test("CPU traversal preserves multiple and empty initial-state sets.")
    func testCPUInitialStates() async {
        let original = KripkeStructure.pingPong
        let initialSets: [Set<Node>] = [[original.nodes[0], original.nodes[4]], []]
        for initialStates in initialSets {
            let component = KripkeStructure(
                nodes: original.nodes,
                edges: original.edges,
                initialStates: initialStates
            )
            let actual = await KripkeStructure(
                arrangement: .pingPongArrangement,
                kripkeStructures: [.pingPong(): component],
                engine: .CPU
            )
            #expect(actual.initialStates == Set(initialStates.map(\.toPingPongNode)))
            #expect(actual.initialStates.isSubset(of: Set(actual.nodes)))
            if initialStates.isEmpty {
                #expect(actual.nodes.isEmpty)
                #expect(actual.edges.isEmpty)
            }
        }
    }

    /// Check real component and combined structures for repeated targets.
    @Test("Component and combined structures have unique edge targets per source.")
    func testRealStructuresHaveUniqueEdges() async {
        let components: [KripkeStructure] = [.pingPongSingle, .pingPong, .quickTimer]
        #expect(KripkeStructure.pingPong.edges.values.contains { $0.count > 1 })
        for structure in components {
            #expect(!structure.edges.isEmpty)
            for edges in structure.edges.values {
                #expect(Set(edges.map(\.target)).count == edges.count)
            }
        }

        let engines: [Engine] = Engine.default == .CPU ? [.CPU] : [.CPU, .default]
        for engine in engines {
            let single = await KripkeStructure(
                arrangement: .pingPongArrangement,
                kripkeStructures: [.pingPong(): .pingPongSingle],
                engine: engine
            )
            let combined = await KripkeStructure(
                arrangement: .pingPongQuickTimerArrangement,
                kripkeStructures: [.pingPong(): .pingPong, .quickTimer(): .quickTimer],
                engine: engine
            )
            expectSameGraph(combined, .combinedStructure)
            for structure in [single, combined] {
                #expect(!structure.edges.isEmpty)
                for edges in structure.edges.values {
                    #expect(Set(edges.map(\.target)).count == edges.count)
                }
            }
        }
    }

    /// Verify duplicate component transitions do not duplicate combined edges.
    @Test("CPU traversal removes duplicate transitions from both machines.")
    func testCPUMultipleMachineDuplicateEdges() async {
        func duplicateEdges(_ structure: KripkeStructure) -> KripkeStructure {
            KripkeStructure(
                nodes: structure.nodes,
                edges: structure.edges.mapValues { $0.flatMap { [$0, $0] } },
                initialStates: structure.initialStates
            )
        }

        let actual = await KripkeStructure(
            arrangement: .pingPongQuickTimerArrangement,
            kripkeStructures: [
                .pingPong(): duplicateEdges(.pingPong),
                .quickTimer(): duplicateEdges(.quickTimer),
            ],
            engine: .CPU
        )

        expectSameGraph(actual, .combinedStructure)
    }

    /// Test that a writer can change a shared signal while another machine retains its input.
    @Test("Shared output changes retain their incoming edge.")
    func testSharedOutputChange() async throws {
        let arrangement = Arrangement.pingPongQuickTimerArrangement
        let pingPong = KripkeStructure.pingPong
        let quickTimer = KripkeStructure.quickTimer
        let instances: [MachineInstance] = [.pingPong(), .quickTimer()]
        let source = Node(
            node: CombinedNode(nodes: [pingPong.nodes[4], quickTimer.nodes[2]], instances: instances),
            arrangement: arrangement
        )
        let target = Node(
            node: CombinedNode(nodes: [pingPong.nodes[8], quickTimer.nodes[3]], instances: instances),
            arrangement: arrangement
        )
        let structure = await KripkeStructure(
            arrangement: arrangement,
            kripkeStructures: [.pingPong(): pingPong, .quickTimer(): quickTimer],
            engine: .default
        )
        let edges = try #require(structure.edges[source])
        #expect(edges.contains { $0.target == target })
        #expect(structure.nodes.contains(target))
        #expect(source.properties[.x] == .bit(value: .low))
        #expect(target.properties[.x] == .bit(value: .high))
    }

    /// Test duplicate edges do not repeatedly schedule cyclic jobs.
    @Test("Duplicate cyclic edges are removed without repeating jobs.")
    func testDuplicateCyclicEdges() async throws {
        let first = KripkeStructure.pingPong.nodes[0]
        let second = KripkeStructure.pingPong.nodes[2]
        let forward = Edge(target: second, cost: .read)
        let backward = Edge(target: first, cost: .write)
        let structure = KripkeStructure(
            nodes: [first, second],
            edges: [first: [forward, forward], second: [backward, backward]],
            initialStates: [first]
        )
        let processor = JobProcessor(store: InMemoryStore())
        let result = try await processor.combineKripkeStructures(
            arrangement: .pingPongArrangement,
            kripkeStructures: [.pingPong(): structure],
            engine: .CPU
        )
        #expect(result.edges.count == 2)
        #expect(result.nodes.count == 2)
        #expect(result.edges[first.toPingPongNode] == [forward.toPingPongEdge])
        #expect(result.edges[second.toPingPongNode] == [backward.toPingPongEdge])
    }

    /// Verify duplicate edges are removed while converging paths retain stable order.
    @Test("CPU traversal removes duplicate edges through converging paths in order.")
    func testCPUConvergingPaths() async {
        let first = KripkeStructure.pingPong.nodes[0]
        let left = KripkeStructure.pingPong.nodes[2]
        let right = Node(
            type: left.type,
            currentState: left.currentState,
            executeOnEntry: left.executeOnEntry,
            nextState: .pong,
            properties: left.properties
        )
        let joined = KripkeStructure.pingPong.nodes[4]
        let nodes = [first, left, right, joined]
        let edges: [Node: [Edge]] = [
            first: [
                Edge(target: left, cost: .read),
                Edge(target: right, cost: .read),
                Edge(target: left, cost: .read),
            ],
            left: [Edge(target: joined, cost: .write)],
            right: [Edge(target: joined, cost: .write)],
            joined: [Edge(target: left, cost: .read)],
        ]
        let structure = KripkeStructure(nodes: nodes, edges: edges, initialStates: [first])
        var expectedEdges = edges
        expectedEdges[first] = [Edge(target: left, cost: .read), Edge(target: right, cost: .read)]
        let expected = KripkeStructure(
            nodes: nodes.map(\.toPingPongNode),
            edges: Dictionary(
                uniqueKeysWithValues: expectedEdges.map {
                    ($0.key.toPingPongNode, $0.value.map(\.toPingPongEdge))
                }
            ),
            initialStates: [first.toPingPongNode]
        )

        let actual = await KripkeStructure(
            arrangement: .pingPongArrangement,
            kripkeStructures: [.pingPong(): structure],
            engine: .CPU
        )

        expectSameGraph(actual, expected)
    }
}

/// Add helper to convert a node to a ping pong node.
extension Node {
    /// Convert to a ping pong node.
    fileprivate var toPingPongNode: Node {
        let rawProperties = self.properties.map {
            switch $0.key {
            case .y:
                return (VariableName.extY, $0.value)
            case .timerPulse:
                return (VariableName.x, $0.value)
            default:
                return ($0.key, $0.value)
            }
        }
        // swiftlint:disable force_unwrapping
        return Node(
            type: self.type,
            currentState: VariableName(rawValue: "\(self.currentState)")!,
            executeOnEntry: self.executeOnEntry,
            nextState: VariableName(rawValue: "\(self.nextState)")!,
            properties: Dictionary(
                uniqueKeysWithValues: rawProperties + [
                    (VariableName(rawValue: "M0_executeOnEntry")!, .boolean(value: self.executeOnEntry))
                ]
            )
        )
        // swiftlint:enable force_unwrapping
    }
}

/// Add helpers.
extension Edge {
    /// Convert to a ping pong edge.
    fileprivate var toPingPongEdge: Edge {
        Edge(target: self.target.toPingPongNode, cost: self.cost)
    }
}
