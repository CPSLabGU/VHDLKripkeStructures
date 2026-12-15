/// Bounds the source lists and targets materialized for one GPU output batch.
struct StoreGPUBatchLimits: Sendable {
    /// Bounds for stores using the general value-based insertion path.
    static let standard = StoreGPUBatchLimits(sources: 4_096, targets: 32_768)
    /// SQLite uses the same bounds after larger transactions regressed performance.
    static let sqlite = standard

    /// Maximum source lists in a batch.
    let sources: Int
    /// Maximum targets unless a single source exceeds this limit.
    let targets: Int

    /// Find a complete, nonempty group of source lists.
    func next(from start: Int, counts: UnsafeBufferPointer<UInt32>) -> (end: Int, targets: Int) {
        precondition(start >= 0 && start < counts.count && self.sources > 0 && self.targets > 0)
        var end = start
        var total = 0
        while end < counts.count && end - start < self.sources {
            let count = Int(counts[end])
            if end > start && count > self.targets - total { break }
            total += count
            end += 1
        }
        return (end, total)
    }
}
