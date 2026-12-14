import Foundation

/// Formats progress messages and counts for standard output.
@usableFromInline
enum ProgressOutput {

    /// Format an integer with grouped digits.
    @usableFromInline
    static func number(_ value: Int) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US")).grouping(.automatic))
    }

    /// Prefix a message with the local date and time.
    @usableFromInline
    static func message(_ text: String, date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        let timestamp = formatter.string(from: date)
        return "[\(timestamp)] \(text)"
    }

    /// Print a timestamped message.
    static func log(_ text: String) {
        print(message(text))
    }
}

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
        let text =
            "Jobs left: \(ProgressOutput.number(totalPending)) "
            + "| Jobs in progress: \(ProgressOutput.number(inFlight)) "
            + "| Jobs processed: \(ProgressOutput.number(processed)) "
            + "| Average job delta: \(ProgressOutput.number(self.deltaTotal / self.deltaCount)) "
            + "| Job delta (last second): \(ProgressOutput.number(self.deltas.average))"
            + (self.writtenCount.map {
                " | Nodes written: \(ProgressOutput.number($0))/"
                    + "\(ProgressOutput.number(processed + totalPending))"
            } ?? "")
        let line = "\r\(ProgressOutput.message(text))\u{1B}[K"
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    /// Print progress for a GPU preparation stage, throttled like `report`.
    mutating func reportPreparation(stage: String, done: Int, total: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        guard done == 0 || done == total || now - self.lastUpdate >= 0.1 else { return }
        self.lastUpdate = now
        let text = "\(stage): \(ProgressOutput.number(done))/\(ProgressOutput.number(total))"
        let line = "\r\(ProgressOutput.message(text))\u{1B}[K" + (done == total ? "\n" : "")
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    /// Print a message on its own line, leaving any in-place progress line intact.
    func phase(_ message: String) {
        FileHandle.standardOutput.write(Data("\n\(ProgressOutput.message(message))\n".utf8))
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
