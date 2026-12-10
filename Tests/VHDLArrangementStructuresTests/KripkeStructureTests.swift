import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines
import VHDLParsing
@Suite
struct KripkeStructureTests {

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
        let ids = try await store.addNodesAndEdges(nodes: [first, second], edges: [[edge], []])
        try await store.makeInitial(node: ids[0])
        #expect(try await store.edges(node: ids[0]) == [edge])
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
