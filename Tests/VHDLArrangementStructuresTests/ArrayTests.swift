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
            ScopedNode(instance: .pingPong(), node: .pingRead),
            ScopedNode(instance: .pingPong(), node: .pingWrite),
            ScopedNode(instance: .pingPong(), node: .pingReadNoPulse),
            ScopedNode(instance: .pingPong(), node: .pingWriteNoPulse),
        ],
        [
            ScopedNode(instance: .timer(), node: .timerRead),
            ScopedNode(instance: .timer(), node: .timerWrite),
            ScopedNode(instance: .timer(), node: .timerReadPulse),
            ScopedNode(instance: .timer(), node: .timerWritePulse),
            ScopedNode(instance: .timer(), node: .timerWriteSetPulse),
        ],
    ]

    /// The instances.
    let instances: [MachineInstance] = [.pingPong(), .timer()]

    /// Parallel chunk maps preserve order, use every element once, and propagate errors.
    @Test("Ordered chunk maps preserve order across worker boundaries and rethrow errors.")
    func testOrderedChunkMap() async throws {
        let values = Array(0..<1_003)
        #expect(
            try await values.orderedChunkMap(minimumChunk: 1) { $0.map { $0 * 2 } } == values.map { $0 * 2 }
        )
        #expect(try await [Int]().orderedChunkMap { $0.map { $0 } }.isEmpty)
        #expect(try await [7].orderedChunkMap(minimumChunk: 1) { $0.map { $0 + 1 } } == [8])
        let lengths = try await values.orderedChunkMap(minimumChunk: 1) { [$0.count] }
        #expect(lengths.reduce(0, +) == values.count)
        await #expect(throws: CancellationError.self) {
            _ = try await values.orderedChunkMap(minimumChunk: 1) { chunk -> [Int] in
                if chunk.contains(500) { throw CancellationError() }
                return Array(chunk)
            }
        }
    }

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
        #expect([[1], [], [2]].cartesianProduct.isEmpty)
        #expect([[1], [2, 3], [4]].cartesianProduct == [[1, 2, 4], [1, 3, 4]])
        #expect([[1, 1], [2, 3]].cartesianProduct == [[1, 2], [1, 3], [1, 2], [1, 3]])
        #expect(
            [[1, 2], [3, 4], [5, 6]].cartesianProduct == [
                [1, 3, 5], [1, 3, 6], [1, 4, 5], [1, 4, 6],
                [2, 3, 5], [2, 3, 6], [2, 4, 5], [2, 4, 6],
            ]
        )
        #expect([Set([1])].cartesianProduct == [[1]])
    }

    /// Lazy products preserve ordering and can be consumed without evaluating every combination.
    @Test("Lazy Cartesian products preserve ordering and support partial iteration.")
    func testLazyCartesianProduct() {
        let factors = [[1, 2], [3, 4], [5, 6]]
        #expect(Array(factors.lazyCartesianProduct) == factors.cartesianProduct)
        #expect(Array([[Int]]().lazyCartesianProduct) == [[]])
        #expect(Array([[1], [], [2]].lazyCartesianProduct).isEmpty)
        #expect(Array([[1, 1], [2, 3]].lazyCartesianProduct) == [[1, 2], [1, 3], [1, 2], [1, 3]])
        let slices = [Array(0..<5)[1..<3], Array(5..<10)[2..<4]]
        #expect(Array(slices.lazyCartesianProduct) == slices.cartesianProduct)
        #expect(Array([Set([1])].lazyCartesianProduct) == [[1]])

        let largeProduct = Array(repeating: [0, 1], count: 80).lazyCartesianProduct
        let first = Array(repeating: 0, count: 80)
        #expect(Array(largeProduct.prefix(2)) == [first, Array(repeating: 0, count: 79) + [1]])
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
