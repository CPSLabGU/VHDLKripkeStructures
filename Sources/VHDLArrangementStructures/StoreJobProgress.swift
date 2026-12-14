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

@usableFromInline
struct ProgressEstimate {
    private let startTime: TimeInterval
    private let startCount: Int

    init(now: TimeInterval, count: Int) {
        self.startTime = now
        self.startCount = count
    }

    func description(done: Int, total: Int, now: TimeInterval, totalIsFinal: Bool = true) -> String {
        let fraction = total > 0 ? min(1, max(0, Double(done) / Double(total))) : 1
        let percentage = String(format: "%.1f%%", fraction * 100)
        let label = totalIsFinal ? percentage : "\(percentage) of discovered"
        let elapsed = now - self.startTime
        let completed = done - self.startCount
        let eta: String
        if totalIsFinal && done >= total {
            eta = "0s"
        } else if totalIsFinal && completed > 0 && elapsed > 0 {
            let seconds = (Double(max(0, total - done)) * elapsed / Double(completed)).rounded(.up)
            if seconds.isFinite && seconds < Double(Int.max) {
                let duration = Int(seconds)
                let hours = duration / 3600
                let minutes = (duration % 3600) / 60
                eta =
                    hours > 0
                    ? "\(hours)h \(minutes)m" : minutes > 0 ? "\(minutes)m \(duration % 60)s" : "\(duration)s"
            } else {
                eta = "--"
            }
        } else {
            eta = "--"
        }
        return "\(label), ETA: \(eta)"
    }
}

/// Why GPU output is being written to the destination store.
enum StoreGPUWriteReason: Equatable, Sendable {
    /// Allocated GPU buffers reached the working-set threshold.
    case memoryPressure
    /// Output could not be retained within the cache or buffer allocation limits.
    case cacheLimit
    /// Exploration completed and the remaining cached output is being written.
    case final

    /// Explain the cause and whether traversal has more work.
    func description(pending: Int) -> String {
        switch self {
        case .final:
            return "Exploration complete; writing remaining cached GPU output."
        case .memoryPressure, .cacheLimit:
            let reason =
                self == .memoryPressure
                ? "GPU memory pressure" : "GPU output cache limit or allocation failure"
            let next =
                pending > 0
                ? "Exploration will resume afterward (\(ProgressOutput.number(pending)) nodes pending)."
                : "No nodes are currently pending; exploration will finish after this write."
            return "\(reason); writing GPU output. \(next)"
        }
    }
}

/// Tracks one fixed-size GPU output write, independently of exploration.
struct StoreWriteProgress {
    /// Number of source adjacency lists in this write.
    let total: Int
    /// Number of source adjacency lists committed so far.
    private(set) var written = 0
    /// Rate estimate scoped to this write.
    private let estimate: ProgressEstimate

    /// Start estimating before the first batch is written.
    init(total: Int, now: TimeInterval) {
        self.total = total
        self.estimate = ProgressEstimate(now: now, count: 0)
    }

    /// Count a committed batch.
    mutating func record(sources: Int) {
        precondition(sources >= 0 && sources <= self.total - self.written)
        self.written += sources
    }

    /// Format progress and the ETA for the current write only.
    func description(now: TimeInterval, date: Date = Date()) -> String {
        let estimate = self.estimate.description(done: self.written, total: self.total, now: now)
        let text = "Nodes written: \(ProgressOutput.number(self.written))/\(ProgressOutput.number(self.total)) "
            + "(\(estimate))"
        return ProgressOutput.message(text, date: date)
    }
}

/// Throttles traversal progress output and tracks short-term queue deltas.
@usableFromInline
struct StoreJobProgress {
    /// Most recent processed count, including updates suppressed by throttling.
    private(set) var processedCount = 0
    private var preparationStage: String?
    private var preparationEstimate: ProgressEstimate?
    /// Current write, independent of any previous write phases.
    private var writeProgress: StoreWriteProgress?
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
        let line = "\r\(ProgressOutput.message(text))\u{1B}[K"
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    /// Print progress for a GPU preparation stage, throttled like `report`.
    mutating func reportPreparation(stage: String, done: Int, total: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        if self.preparationStage != stage {
            self.preparationStage = stage
            self.preparationEstimate = ProgressEstimate(now: now, count: done)
        }
        guard done == 0 || done == total || now - self.lastUpdate >= 0.1 else { return }
        self.lastUpdate = now
        let estimate = self.preparationEstimate?.description(done: done, total: total, now: now) ?? ""
        let text = "\(stage): \(ProgressOutput.number(done))/\(ProgressOutput.number(total)) (\(estimate))"
        let line = "\r\(ProgressOutput.message(text))\u{1B}[K" + (done == total ? "\n" : "")
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    /// Print a message on its own line, leaving any in-place progress line intact.
    func phase(_ message: String) {
        FileHandle.standardOutput.write(Data("\n\(ProgressOutput.message(message))\n".utf8))
    }

    /// Begin a known-size write before its first batch, so its ETA excludes exploration time.
    mutating func beginWrite(reason: StoreGPUWriteReason, total: Int, pending: Int, processed: Int) {
        self.processedCount = processed
        self.phase(reason.description(pending: pending))
        self.writeProgress = StoreWriteProgress(total: total, now: ProcessInfo.processInfo.systemUptime)
        self.lastUpdate = -Double.infinity
        self.reportWritten(sources: 0)
    }

    /// Record sources written during this flush, keeping its progress line short.
    mutating func reportWritten(sources: Int) {
        guard var progress = self.writeProgress else {
            preconditionFailure("A GPU write must be started before reporting progress.")
        }
        progress.record(sources: sources)
        self.writeProgress = progress
        let now = ProcessInfo.processInfo.systemUptime
        guard progress.written == progress.total || now - self.lastUpdate >= 0.1 else { return }
        self.lastUpdate = now
        let line = "\r\u{1B}[K\(progress.description(now: now))"
        FileHandle.standardOutput.write(Data(line.utf8))
        if progress.written == progress.total {
            self.writeProgress = nil
            self.finish()
        }
    }

    /// Finish the progress line before subsequent output.
    @inlinable
    func finish() {
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
