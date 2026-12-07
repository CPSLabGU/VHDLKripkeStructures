import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLMachines
import VHDLParsing

/// Tests for array extensions.
@Suite
struct ArrayTests {

    /// The nodes in all kripke structures.
    let nodes: [[ScopedNode]] = [
        [
            ScopedNode(instance: .pingPong(), node: .pingReadNode),
            ScopedNode(instance: .pingPong(), node: .pingWriteNode),
            ScopedNode(instance: .pingPong(), node: .pingReadNodeNoPulse),
            ScopedNode(instance: .pingPong(), node: .pingWriteNodeNoPulse),
        ],
        [
            ScopedNode(instance: .timer(), node: .timerReadNode),
            ScopedNode(instance: .timer(), node: .timerWriteNode),
            ScopedNode(instance: .timer(), node: .timerReadNodePulse),
            ScopedNode(instance: .timer(), node: .timerWriteNodePulse),
            ScopedNode(instance: .timer(), node: .timerWriteNodeSetPulse),
        ],
    ]

    /// The instances.
    let instances: [MachineInstance] = [.pingPong(), .timer()]

    /// Test cartesian product.
    @Test("Test cartesian product functionality.")
    func testCartesianProduct() {
        let original = [[1, 2], [3, 4]]
        let expected = [[1, 3], [1, 4], [2, 3], [2, 4]]
        #expect(original.cartesianProduct == expected)
    }

    /// Cartesian product edge cases.
    @Test("Cartesian product handles empty inputs and uneven sizes.")
    func testCartesianProductEdgeCases() {
        #expect([[Int]]().cartesianProduct == [[]])
        #expect([[1, 2], []].cartesianProduct.isEmpty)
        #expect([[1], [2, 3], [4]].cartesianProduct == [[1, 2, 4], [1, 3, 4]])
        #expect([Set([1])].cartesianProduct == [[1]])
    }

    /// Concurrent map on an empty collection.
    @Test("concurrentMap returns an empty array for an empty collection.")
    func testConcurrentMapEmpty() async {
        let result = await [Int]().concurrentMap { $0 * 2 }
        #expect(result.isEmpty)
    }

    /// Concurrent map keeps order.
    @Test("concurrentMap transforms every element and preserves order.")
    func testConcurrentMap() async {
        let single = await [3].concurrentMap { $0 * 2 }
        #expect(single == [6])
        let values = Array(0..<1000)
        let result = await values.concurrentMap { $0 * 2 }
        #expect(result == values.map { $0 * 2 })
        let strings = await values.concurrentMap { "\($0)" }
        #expect(strings == values.map { "\($0)" })
    }

    /// Concurrent map works on slices that do not start at zero.
    @Test("concurrentMap supports collections with a non-zero start index.")
    func testConcurrentMapSlice() async {
        let slice = Array(0..<100)[10..<57]
        let result = await slice.concurrentMap { $0 + 1 }
        #expect(result == slice.map { $0 + 1 })
    }

    /// Concurrent filter on an empty collection.
    @Test("concurrentFilter returns an empty array for an empty collection.")
    func testConcurrentFilterEmpty() async {
        let result = await [Int]().concurrentFilter { _ in true }
        #expect(result.isEmpty)
    }

    /// Concurrent filter keeps order.
    @Test("concurrentFilter keeps matching elements in order.")
    func testConcurrentFilter() async {
        let values = Array(0..<1000)
        let evens = await values.concurrentFilter { $0.isMultiple(of: 2) }
        #expect(evens == values.filter { $0.isMultiple(of: 2) })
        let all = await values.concurrentFilter { _ in true }
        #expect(all == values)
        let none = await values.concurrentFilter { _ in false }
        #expect(none.isEmpty)
        let single = await [5].concurrentFilter { $0 == 5 }
        #expect(single == [5])
    }

    /// Concurrent filter works on slices that do not start at zero.
    @Test("concurrentFilter supports collections with a non-zero start index.")
    func testConcurrentFilterSlice() async {
        let slice = Array(0..<100)[10..<57]
        let result = await slice.concurrentFilter { $0.isMultiple(of: 3) }
        #expect(result == slice.filter { $0.isMultiple(of: 3) })
    }

}
