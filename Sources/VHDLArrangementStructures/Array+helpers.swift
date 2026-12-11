import Foundation
import VHDLMachines
import VHDLParsing

/// A Cartesian product that generates combinations on demand.
struct CartesianProduct<Factor: Collection>: Sequence {
    /// Iterates over each combination of the input collections.
    struct Iterator: IteratorProtocol {
        /// The collections to combine.
        private let factors: [Factor]
        /// Current position in each collection.
        private var indices: [Factor.Index]
        /// Whether every product combination has been returned.
        private var isFinished: Bool

        /// Initialise the iterator.
        init(factors: [Factor]) {
            self.factors = factors
            self.indices = factors.map(\.startIndex)
            self.isFinished = factors.contains { $0.isEmpty }
        }

        /// Return the next combination.
        mutating func next() -> [Factor.Element]? {
            guard !isFinished else {
                return nil
            }
            let result = factors.indices.map { factors[$0][indices[$0]] }
            for index in factors.indices.reversed() {
                factors[index].formIndex(after: &indices[index])
                if indices[index] != factors[index].endIndex {
                    return result
                }
                indices[index] = factors[index].startIndex
            }
            isFinished = true
            return result
        }
    }

    /// The collections to combine.
    let factors: [Factor]

    /// Create an iterator over the product.
    func makeIterator() -> Iterator {
        Iterator(factors: factors)
    }
}

/// Add cartesian product.
extension Array where Element: Collection {
    /// The Cartesian product of the collections, generated on demand.
    var lazyCartesianProduct: CartesianProduct<Element> {
        CartesianProduct(factors: self)
    }

    /// The cartesian product of the array of collections.
    ///
    /// For example, `[[1, 2], [3, 4]].cartesianProduct` will produce `[[1, 3], [1, 4], [2, 3], [2, 4]]`.
    @inlinable var cartesianProduct: [[Element.Element]] {
        self.reduce(into: [[]]) { matrix, array in
            matrix = matrix.flatMap { row in
                array.map { element in
                    row + [element]
                }
            }
        }
    }
}

/// Add concurrent map.
extension Collection where Self: Sendable, Element: Sendable, Index == Int {
    /// Performs a concurrent map operation on the array.
    @inlinable
    func concurrentMap<Output: Sendable>(
        _ transform: @escaping @Sendable (Element) async -> Output
    ) async -> [Output] {
        guard !isEmpty else {
            return []
        }
        let workerCount = Swift.min(count, ProcessInfo.processInfo.activeProcessorCount)
        return await withTaskGroup(of: (Int, [Output]).self) { group in
            for worker in 0..<workerCount {
                let start = count / workerCount * worker + Swift.min(worker, count % workerCount)
                let end = start + count / workerCount + (worker < count % workerCount ? 1 : 0)
                group.addTask {
                    var results: [Output] = []
                    results.reserveCapacity(end - start)
                    var index = self.index(self.startIndex, offsetBy: start)
                    for _ in start..<end {
                        results.append(await transform(self[index]))
                        self.formIndex(after: &index)
                    }
                    return (worker, results)
                }
            }
            var batches: [[Output]] = .init(repeating: [], count: workerCount)
            for await (worker, results) in group {
                batches[worker] = results
            }
            return batches.flatMap { $0 }
        }
    }

    /// A filter that executes concurrently on the array elements.
    @inlinable
    func concurrentFilter(_ isIncluded: @escaping @Sendable (Element) async -> Bool) async -> [Element] {
        guard !isEmpty else {
            return []
        }
        let workerCount = Swift.min(count, ProcessInfo.processInfo.activeProcessorCount)
        return await withTaskGroup(of: (Self.Index, [Element]).self) { group in
            for worker in 0..<workerCount {
                let start = count / workerCount * worker + Swift.min(worker, count % workerCount)
                let end = start + count / workerCount + (worker < count % workerCount ? 1 : 0)
                group.addTask {
                    var results: [Element] = []
                    results.reserveCapacity(end - start)
                    var index = self.index(self.startIndex, offsetBy: start)
                    for _ in start..<end {
                        let element = self[index]
                        if await isIncluded(element) {
                            results.append(element)
                        }
                        self.formIndex(after: &index)
                    }
                    return (worker, results)
                }
            }
            var batches: [[Element]] = .init(repeating: [], count: workerCount)
            for await (worker, results) in group {
                batches[worker] = results
            }
            return batches.flatMap { $0 }
        }
    }
}

// /// Add concurrent cartesian product.
// extension Array where Element: Collection & Sendable, Element.Element: Sendable {
//     /// Evaluates the concurrent cartesian product of the array of collections.
//     fileprivate var concurrentCartesianProduct: [[Element.Element]] {
//         get async {
//             var matrix: [[Element.Element]] = [[]]
//             for collection in self {
//                 let rows = matrix
//                 let elements = [Element.Element](collection)
//                 let indices = [Int](0..<(rows.count * elements.count))
//                 matrix = await indices.concurrentMap { index in
//                     rows[index / elements.count] + [elements[index % elements.count]]
//                 }
//             }
//             return matrix
//         }
//     }
// }
