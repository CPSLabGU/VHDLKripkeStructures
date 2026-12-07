import Foundation
import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLMachines
import VHDLParsing

/// Tests for ``CombinedNode``.
@Suite
struct CombinedNodeTests {
    /// The nodes.
    let nodes: [Node] = [.pingReadNode, .timerReadNodePulse]

    /// The names of the instances.
    let instances: [MachineInstance] = [.pingPong(), .timer()]

    /// The node under test.
    var node: CombinedNode

    /// Initialise node.
    init() {
        self.node = CombinedNode(nodes: self.nodes, instances: self.instances)
    }

    /// Test names.
    @Test("Set properties correctly.")
    func testProperties() {
        #expect(node.nodes == self.nodes)
        #expect(node.instances == self.instances)
        #expect(node.instanceNames == [.m0, .m1])
        #expect(node.type == .read)
        #expect(!node.executeOnEntry)
    }

    /// Name is calculated correctly.
    @Test("Name is calculated correctly.")
    func testName() throws {
        let expected = try #require(VariableName(rawValue: "Ping__CountTime"))
        #expect(node.name == expected)
    }

    /// Next state is calculated correctly.
    @Test("Next state is calculated correctly.")
    func testNextState() throws {
        let expected = try #require(VariableName(rawValue: "Ping__CountTime"))
        #expect(node.nextState == expected)
    }

    /// Can create from scoped nodes.
    @Test("Can create combined node from scoped nodes.")
    func testScopedNodes() throws {
        let scopedNodes = [
            ScopedNode(instance: self.instances[0], node: self.nodes[0]),
            ScopedNode(instance: self.instances[1], node: self.nodes[1]),
        ]
        let combined = CombinedNode(scopedNodes: scopedNodes)
        #expect(combined == self.node)
    }

    /// Test property creation.
    @Test("Check that properties are derived correctly.")
    func testDerivedProperties() {
        // swiftlint:disable force_unwrapping
        let expected: [VariableName: SignalLiteral] = [
            VariableName(rawValue: "M0_y")!: .bit(value: .low),
            VariableName(rawValue: "M0_timerPulse")!: .bit(value: .high),
            VariableName(rawValue: "M0_executeOnEntry")!: .boolean(value: true),
            VariableName(rawValue: "M1_pulse")!: .bit(value: .high),
            VariableName(rawValue: "M1_counter")!: .integer(value: 0),
            VariableName(rawValue: "M1_executeOnEntry")!: .boolean(value: false),
        ]
        // swiftlint:enable force_unwrapping
        #expect(node.properties() == expected)
    }

    /// Test properties remove external variables from scoped values.
    @Test("Check that derived properties include external variables correctly.")
    func testExternalsInProperties() {
        // swiftlint:disable force_unwrapping
        let expected: [VariableName: SignalLiteral] = [
            .extY: .bit(value: .low),
            .x: .bit(value: .high),
            VariableName(rawValue: "M0_executeOnEntry")!: .boolean(value: true),
            VariableName(rawValue: "M1_counter")!: .integer(value: 0),
            VariableName(rawValue: "M1_executeOnEntry")!: .boolean(value: false),
        ]
        // swiftlint:enable force_unwrapping
        #expect(node.properties(arrangement: .testArrangement) == expected)
    }

    /// Test description.
    @Test("Test custom description is formatted correctly.")
    func testDescription() {
        let expected = """
            M0: \(nodes[0].description)
            M1: \(nodes[1].description)
            """
        #expect(node.description == expected)
    }

    /// Nodes are sorted by instance.
    @Test("Initialiser sorts nodes and instances.")
    func testSorting() throws {
        let reversed = CombinedNode(nodes: [nodes[1], nodes[0]], instances: [instances[1], instances[0]])
        #expect(reversed == node)
        #expect(reversed.nodes == nodes)
        #expect(reversed.instances == instances)
        let name = try #require(VariableName(rawValue: "Ping__CountTime"))
        #expect(reversed.name == name)
        #expect(reversed.nextState == name)
    }

    /// Write nodes.
    @Test("Write nodes have the write type and combined state names.")
    func testWriteNode() throws {
        let write = CombinedNode(nodes: [.pingWriteNode, .timerWriteNodePulse], instances: instances)
        #expect(write.type == .write)
        #expect(!write.executeOnEntry)
        let name = try #require(VariableName(rawValue: "Ping__CountTime"))
        let nextState = try #require(VariableName(rawValue: "Pong__CountTime"))
        #expect(write.name == name)
        #expect(write.nextState == nextState)
    }

    /// Execute on entry requires all nodes.
    @Test("executeOnEntry is only true when every node executes on entry.")
    func testExecuteOnEntry() {
        let allEntry = CombinedNode(
            nodes: [.pingReadNode, .pingReadNode],
            instances: [.pingPong(name: .m0), .pingPong(name: .m1)]
        )
        #expect(allEntry.executeOnEntry)
        #expect(!node.executeOnEntry)
    }

    /// Single node names do not have separators.
    @Test("A single node uses its state names directly.")
    func testSingleNode() throws {
        let single = CombinedNode(nodes: [.pingWriteNode], instances: [.pingPong()])
        #expect(single.instanceNames == [.m0])
        #expect(single.type == .write)
        #expect(single.name == .ping)
        #expect(single.nextState == .pong)
        #expect(single.description == "M0: \(Node.pingWriteNode.description)")
    }

    /// Long names are truncated.
    @Test("State names are truncated to fit within the character limit.")
    func testLongNames() throws {
        let longState = try #require(VariableName(rawValue: String(repeating: "a", count: 200)))
        let longNode = Node(
            type: .read,
            currentState: longState,
            executeOnEntry: true,
            nextState: longState,
            properties: [:]
        )
        let combined = CombinedNode(nodes: [longNode, .timerReadNode], instances: instances)
        let expected = String(repeating: "a", count: 126) + "__CountTime"
        #expect(combined.name.rawValue == expected)
        #expect(combined.nextState.rawValue == expected)
    }

    /// Equality.
    @Test("Equality compares nodes and instances.")
    func testEquality() {
        #expect(node == CombinedNode(nodes: nodes, instances: instances))
        let differentNodes = CombinedNode(
            nodes: [.pingReadNodeNoPulse, .timerReadNodePulse],
            instances: instances
        )
        #expect(node != differentNodes)
        let differentInstances = CombinedNode(
            nodes: nodes,
            instances: [.pingPong(name: .m0), .timer(name: .m2)]
        )
        #expect(node != differentInstances)
    }

    /// Hashing.
    @Test("Hashing is consistent with equality.")
    func testHashing() {
        let same = CombinedNode(nodes: nodes, instances: instances)
        let different = CombinedNode(
            nodes: [.pingReadNodeNoPulse, .timerReadNodePulse],
            instances: instances
        )
        #expect(node.hashValue == same.hashValue)
        let set: Set<CombinedNode> = [node, same, different]
        #expect(set.count == 2)
    }

    /// Codable.
    @Test("CombinedNode survives a Codable round trip.")
    func testCodable() throws {
        let data = try JSONEncoder().encode(node)
        let decoded = try JSONDecoder().decode(CombinedNode.self, from: data)
        #expect(decoded == node)
    }

    /// Excluding properties.
    @Test("Excluded properties are removed from the scoped properties.")
    func testExcludingProperties() {
        let properties = node.properties(excluding: [.m0: [.y, .timerPulse], .m1: [.counter]])
        // swiftlint:disable force_unwrapping
        let expected: [VariableName: SignalLiteral] = [
            VariableName(rawValue: "M0_executeOnEntry")!: .boolean(value: true),
            VariableName(rawValue: "M1_pulse")!: .bit(value: .high),
            VariableName(rawValue: "M1_executeOnEntry")!: .boolean(value: false),
        ]
        // swiftlint:enable force_unwrapping
        #expect(properties == expected)
        #expect(node.properties(excluding: [.m2: [.y]]) == node.properties())
    }

    /// Write node externals.
    @Test("Write nodes take external values from the machines that drive them.")
    func testWriteExternalsInProperties() {
        let write = CombinedNode(nodes: [.pingWriteNode, .timerWriteNodePulse], instances: instances)
        // swiftlint:disable force_unwrapping
        let expected: [VariableName: SignalLiteral] = [
            .extY: .bit(value: .high),
            .x: .bit(value: .low),
            VariableName(rawValue: "M0_executeOnEntry")!: .boolean(value: true),
            VariableName(rawValue: "M1_counter")!: .integer(value: 1),
            VariableName(rawValue: "M1_executeOnEntry")!: .boolean(value: false),
        ]
        // swiftlint:enable force_unwrapping
        #expect(write.properties(arrangement: .testArrangement) == expected)
    }

    /// Externals that no machine uses are pruned.
    @Test("External variables that are not used by any instance are pruned.")
    func testUnusedExternalsPruned() {
        let timerOnly = CombinedNode(nodes: [.timerReadNodePulse], instances: [.timer()])
        // swiftlint:disable force_unwrapping
        let expected: [VariableName: SignalLiteral] = [
            .x: .bit(value: .high),
            VariableName(rawValue: "M1_counter")!: .integer(value: 0),
            VariableName(rawValue: "M1_executeOnEntry")!: .boolean(value: false),
        ]
        // swiftlint:enable force_unwrapping
        #expect(timerOnly.properties(arrangement: .testArrangement) == expected)
    }
}
