#if canImport(Metal)
import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLMachines
import VHDLParsing

/// Test suite for `GPUFrontierExpander`.
@Suite
struct GPUFrontierExpanderTests {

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
                    Edge(target: second, cost: .readCost),
                    Edge(target: second, cost: .readCost),
                ],
                second: [
                    Edge(target: first, cost: .writeCost),
                    Edge(target: first, cost: .writeCost),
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

}
#endif
