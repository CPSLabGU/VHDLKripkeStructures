import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLMachines
import VHDLParsing

/// Tests that cached combined-node construction matches the original conversion.
@Suite
struct CombinedNodeBuilderTests {

    /// Every same-type component pairing builds the same node as `Node(node:arrangement:)`.
    @Test("Cached parts build the same nodes as CombinedNode conversion.")
    func testMatchesCombinedNodeConversion() throws {
        let arrangement = Arrangement.pingPongQuickTimerArrangement
        let instances = arrangement.allInstances
        let builder = try CombinedNodeBuilder(arrangement: arrangement, instances: instances)
        let structures: [LLFSMInstance: KripkeStructure] = [
            .pingPong(): .pingPong, .quickTimer(): .quickTimer,
        ]
        let components = try instances.map { try #require(structures[$0]).nodes }
        let expected = Set(KripkeStructure.combinedStructure.nodes)
        var names = CombinedNodeBuilder.NameCache()
        var built = 0
        for pair in components.lazyCartesianProduct where pair.allSatisfy({ $0.type == pair[0].type }) {
            let parts = try pair.enumerated().map { try builder.part($0.element, instance: $0.offset) }
            guard let actual = try? builder.build(parts, names: &names) else {
                continue
            }
            let original = Node(
                node: CombinedNode(nodes: pair, instances: instances),
                arrangement: arrangement
            )
            #expect(actual == original)
            #expect(actual.currentState.rawValue == original.currentState.rawValue)
            #expect(actual.nextState.rawValue == original.nextState.rawValue)
            #expect(
                Set(actual.properties.keys.map(\.rawValue)) == Set(original.properties.keys.map(\.rawValue))
            )
            built += 1
        }
        #expect(built >= expected.count)
        #expect(!names.isEmpty)
    }

    /// Reachable combined nodes are all reproducible from their component parts.
    @Test("Every reachable combined node is buildable from cached parts.")
    func testReachableNodes() throws {
        let arrangement = Arrangement.pingPongQuickTimerArrangement
        let instances = arrangement.allInstances
        let builder = try CombinedNodeBuilder(arrangement: arrangement, instances: instances)
        let structures: [LLFSMInstance: KripkeStructure] = [
            .pingPong(): .pingPong, .quickTimer(): .quickTimer,
        ]
        let components = try instances.map { try #require(structures[$0]).nodes }
        var names = CombinedNodeBuilder.NameCache()
        var reachable: Set<Node> = []
        for pair in components.lazyCartesianProduct where pair.allSatisfy({ $0.type == pair[0].type }) {
            let parts = try pair.enumerated().map { try builder.part($0.element, instance: $0.offset) }
            if let node = try? builder.build(parts, names: &names) { reachable.insert(node) }
        }
        #expect(Set(KripkeStructure.combinedStructure.nodes).isSubset(of: reachable))
    }

    /// Mismatched node types are rejected rather than terminating the process.
    @Test("Parts with different node types are rejected.")
    func testMixedTypes() throws {
        let arrangement = Arrangement.pingPongQuickTimerArrangement
        let instances = arrangement.allInstances
        let builder = try CombinedNodeBuilder(arrangement: arrangement, instances: instances)
        let structures: [LLFSMInstance: KripkeStructure] = [
            .pingPong(): .pingPong, .quickTimer(): .quickTimer,
        ]
        let first = try #require(structures[instances[0]]?.nodes.first { $0.type == .read })
        let second = try #require(structures[instances[1]]?.nodes.first { $0.type == .write })
        var names = CombinedNodeBuilder.NameCache()
        let parts = [try builder.part(first, instance: 0), try builder.part(second, instance: 1)]
        #expect(throws: (any Error).self) { try builder.build(parts, names: &names) }
    }

    /// Reject instance lists that cannot produce valid combined state names.
    @Test("Builder rejects empty and oversized instance lists.")
    func testInvalidInstanceLists() throws {
        let arrangement = Arrangement.pingPongArrangement
        let instance = try #require(arrangement.allInstances.first)

        #expect(throws: (any Error).self) {
            try CombinedNodeBuilder(arrangement: arrangement, instances: [])
        }
        #expect(throws: (any Error).self) {
            try CombinedNodeBuilder(
                arrangement: arrangement,
                instances: Array(repeating: instance, count: 128)
            )
        }
    }

    /// Reject parts whose count does not match the builder's instance count.
    @Test("Builder rejects an incorrect parts count.")
    func testIncorrectPartsCount() throws {
        let arrangement = Arrangement.pingPongArrangement
        let builder = try CombinedNodeBuilder(
            arrangement: arrangement,
            instances: arrangement.allInstances
        )
        var names = CombinedNodeBuilder.NameCache()

        #expect(throws: (any Error).self) { try builder.build([], names: &names) }
    }
}
