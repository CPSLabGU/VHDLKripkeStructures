import Foundation

/// Throttles traversal progress output and tracks short-term queue deltas.
@usableFromInline
struct StoreJobProgress {
    /// Most recent processed count, including updates suppressed by throttling.
    private(set) var processedCount = 0
    /// Number of source nodes written to the output store, when writes are tracked separately.
    private var writtenCount: Int?
    /// Recent changes in queued and in-flight work.
    private var deltas = JobDeltaStore()
    /// Most recent update time.
    private var lastUpdate = -Double.infinity
    /// Previous pending-work count.
    private var lastPending = 0
    /// Sum of sampled changes.
    private var deltaTotal = 0
    /// Number of sampled changes.
    private var deltaCount = 0

    /// Create a new progress tracker.
    @inlinable
    init() {}

    /// Print pending, in-flight, and processed counts at most ten times per second.
    mutating func report(pending: Int, inFlight: Int, processed: Int, force: Bool = false) {
        self.processedCount = processed
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - self.lastUpdate >= 0.1 else { return }
        self.lastUpdate = now
        let totalPending = pending + inFlight
        let delta = totalPending - self.lastPending
        self.deltas.append(delta: delta)
        self.deltaTotal += delta
        self.deltaCount += 1
        self.lastPending = totalPending
        let line =
            "\rJobs left: \(totalPending) | Jobs in progress: \(inFlight) "
            + "| Jobs Processed: \(processed) | Job Delta Avg: \(self.deltaTotal / self.deltaCount) "
            + "| Job Delta (Last Second): \(self.deltas.average)"
            + (self.writtenCount.map { " | Nodes Written: \($0)/\(processed + totalPending)" } ?? "")
            + "\u{1B}[K"
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    /// Print how many component nodes have been encoded for the GPU, throttled like `report`.
    mutating func reportPreparation(encoded: Int, total: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        guard encoded == 0 || encoded == total || now - self.lastUpdate >= 0.1 else { return }
        self.lastUpdate = now
        let line =
            "\rPreparing GPU tables: \(encoded)/\(total) component nodes encoded\u{1B}[K"
            + (encoded == total ? "\n" : "")
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    /// Print a message on its own line, leaving any in-place progress line intact.
    func phase(_ message: String) {
        FileHandle.standardOutput.write(Data("\n\(message)\n".utf8))
    }

    /// Record sources written to the output store and print the updated counts.
    mutating func reportWritten(sources: Int, pending: Int, processed: Int) {
        self.writtenCount = (self.writtenCount ?? 0) + sources
        self.report(pending: pending, inFlight: 0, processed: processed)
    }

    /// Finish the progress line before subsequent output.
    @inlinable
    func finish() {
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
