import Foundation
import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLMachines
import VHDLParsing

/// Tests for ScopedNode type.
@Suite
struct ScopedNodeTests {

    /// The underlying node.
    let readNode = Node.pingReadNode

    /// The equivalent write node.
    let writeNode = Node.pingWriteNode

    /// The underlying instance.
    let instance = MachineInstance.pingPong(name: .m0)

    /// The scoped node under test.
    var node: ScopedNode

    /// The other node is not used by the externals check.
    private var otherNode: ScopedNode {
        ScopedNode(instance: .timer(), node: .timerReadNodePulse)
    }

    /// Set the node under test.
    init() {
        self.node = ScopedNode(instance: instance, node: readNode)
    }

    /// Test initialiser.
    @Test("ScopedNode initialises stored properties correctly.")
    func testInitialiser() {
        #expect(node.instance == instance)
        #expect(node.node == readNode)
    }

    /// Instance name is derived correctly.
    @Test("Instance name is derived correctly.")
    func testInstanceName() {
        #expect(node.instanceName == instance.name)
    }

    /// Equality works correctly.
    @Test("Equality works correctly.")
    func testEquality() {
        let sameNode = ScopedNode(instance: instance, node: readNode)
        #expect(node == sameNode)
        let differentNode = ScopedNode(
            instance: instance,
            node: writeNode
        )
        #expect(node != differentNode)
        let differentInstanceNode = ScopedNode(instance: MachineInstance.pingPong(name: .x), node: readNode)
        #expect(node != differentInstanceNode)
    }

    /// Test hashing.
    @Test("Hashing works correctly.")
    func testHashing() {
        let nodeSet: Set<ScopedNode> = [node]
        #expect(nodeSet.contains(node))
        let sameNode = ScopedNode(instance: instance, node: readNode)
        #expect(nodeSet.contains(sameNode))
        #expect(nodeSet.contains(node))
        #expect(nodeSet.count == 1)
        let differentNode = ScopedNode(
            instance: instance,
            node: writeNode
        )
        #expect(!nodeSet.contains(differentNode))
        let differentInstanceNode = ScopedNode(instance: MachineInstance.pingPong(name: .x), node: readNode)
        #expect(!nodeSet.contains(differentInstanceNode))
    }

    /// Test hasSameExternals
    @Test("hasSameExternals returns true for node without external mappings.")
    func testHasSameExternalsWithoutVars() {
        let nodeWithoutExternals = ScopedNode(
            instance: MachineInstance(name: .x, type: .x),
            node: Node(
                type: .read,
                currentState: .initial,
                executeOnEntry: true,
                nextState: .ping,
                properties: [:]
            )
        )
        #expect(node.hasSameExternals(as: nodeWithoutExternals, in: .testArrangement, currentState: [:]))
    }

    // /// Shared global variables with different values.
    // @Test("hasSameExternals returns false for node with shared global variables but different values.")
    // func testSharedGlobalsWithDifferentValues() {
    //     #expect(
    //         !node.hasSameExternals(
    //             as: ScopedNode(
    //                 instance: .timer(),
    //                 node: .timerReadNode
    //             ),
    //             in: .testArrangement
    //         )
    //     )
    // }

    /// Shared global variables with the same values.
    @Test("hasSameExternals returns true for node with shared global variables and the same values.")
    func testSharedGlobalsWithSameValues() {
        #expect(
            node.hasSameExternals(
                as: ScopedNode(
                    instance: .timer(),
                    node: .timerReadNodePulse
                ),
                in: .testArrangement,
                currentState: [:]
            )
        )
    }

    /// Read nodes compare external properties against the current state.
    @Test("hasSameExternals for read nodes compares external values to the current state.")
    func testReadExternals() {
        // pingReadNode has y == low, which is mapped to extY.
        #expect(
            node.hasSameExternals(
                as: otherNode,
                in: .testArrangement,
                currentState: [.extY: .bit(value: .low)]
            )
        )
        #expect(
            !node.hasSameExternals(
                as: otherNode,
                in: .testArrangement,
                currentState: [.extY: .bit(value: .high)]
            )
        )
    }

    /// Write nodes compare external properties against the current state.
    @Test("hasSameExternals for write nodes compares external values to the current state.")
    func testWriteExternals() {
        let writeScoped = ScopedNode(instance: instance, node: writeNode)
        // pingWriteNode has y == high, which is mapped to extY.
        #expect(
            writeScoped.hasSameExternals(
                as: otherNode,
                in: .testArrangement,
                currentState: [.extY: .bit(value: .high)]
            )
        )
        #expect(
            !writeScoped.hasSameExternals(
                as: otherNode,
                in: .testArrangement,
                currentState: [.extY: .bit(value: .low)]
            )
        )
    }

    /// External values missing from the current state are ignored.
    @Test("hasSameExternals returns true when the external is missing from the current state.")
    func testExternalsMissingFromState() {
        let writeScoped = ScopedNode(instance: instance, node: writeNode)
        #expect(node.hasSameExternals(as: otherNode, in: .testArrangement, currentState: [:]))
        #expect(writeScoped.hasSameExternals(as: otherNode, in: .testArrangement, currentState: [:]))
        #expect(
            node.hasSameExternals(
                as: otherNode,
                in: .testArrangement,
                currentState: [.x: .bit(value: .high)]
            )
        )
    }

    /// Instances that are not in the arrangement have no external mappings.
    @Test("hasSameExternals returns true when the instance is not in the arrangement.")
    func testExternalsUnknownInstance() {
        let unknownRead = ScopedNode(instance: .pingPong(name: .x), node: readNode)
        let unknownWrite = ScopedNode(instance: .pingPong(name: .x), node: writeNode)
        let state: [ArrangementVariableName: SignalLiteral] = [.extY: .bit(value: .low)]
        #expect(unknownRead.hasSameExternals(as: otherNode, in: .testArrangement, currentState: state))
        #expect(unknownWrite.hasSameExternals(as: otherNode, in: .testArrangement, currentState: state))
    }

    /// Instances with no externally mapped variables are unaffected by the current state.
    @Test("hasSameExternals ignores properties that are not mapped to external variables.")
    func testExternalsUnmappedProperties() {
        let timerRead = ScopedNode(instance: .timer(), node: .timerReadNodePulse)
        let timerWrite = ScopedNode(instance: .timer(), node: .timerWriteNodePulse)
        let state: [ArrangementVariableName: SignalLiteral] = [.extY: .bit(value: .low)]
        #expect(timerRead.hasSameExternals(as: node, in: .testArrangement, currentState: state))
        #expect(timerWrite.hasSameExternals(as: node, in: .testArrangement, currentState: state))
    }

    /// Instance names are compared first.
    @Test("Comparable orders by instance name first.")
    func testComparableByName() {
        let lhs = ScopedNode(instance: .pingPong(name: .m0), node: writeNode)
        let rhs = ScopedNode(instance: .pingPong(name: .m1), node: readNode)
        #expect(lhs < rhs)
        #expect(!(rhs < lhs))
    }

    /// Instance types are compared when the names match.
    @Test("Comparable orders by instance type when names are equal.")
    func testComparableByType() {
        let lhs = ScopedNode(instance: MachineInstance(name: .m0, type: .pingPong), node: writeNode)
        let rhs = ScopedNode(instance: MachineInstance(name: .m0, type: .timer), node: readNode)
        #expect(lhs < rhs)
        #expect(!(rhs < lhs))
    }

    /// Nodes are compared when the instances match.
    @Test("Comparable orders by node when instances are equal.")
    func testComparableByNode() {
        let read = ScopedNode(instance: instance, node: readNode)
        let write = ScopedNode(instance: instance, node: writeNode)
        #expect((read < write) == (readNode < writeNode))
        #expect((write < read) == (writeNode < readNode))
        #expect(read < write || write < read)
        // swiftlint:disable:next identical_operands
        #expect(!(read < read))
    }

    /// Codable round trip.
    @Test("ScopedNode survives a Codable round trip.")
    func testCodable() throws {
        let data = try JSONEncoder().encode(node)
        let decoded = try JSONDecoder().decode(ScopedNode.self, from: data)
        #expect(decoded == node)
    }

}
