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

/// Throttles traversal progress output and tracks short-term queue deltas.
@usableFromInline
struct StoreJobProgress {
    /// Most recent processed count, including updates suppressed by throttling.
    private(set) var processedCount = 0
    /// Number of source nodes written to the output store, when writes are tracked separately.
    private var writtenCount: Int?
    private var preparationStage: String?
    private var preparationEstimate: ProgressEstimate?
    private var writeEstimate: ProgressEstimate?
    private var writeTotalIsFinal = false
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
        var writtenText = ""
        if let written = self.writtenCount {
            let total = processed + totalPending
            writtenText =
                " | Nodes written: \(ProgressOutput.number(written))/\(ProgressOutput.number(total))"
            if let estimate = self.writeEstimate {
                let description = estimate.description(
                    done: written,
                    total: total,
                    now: now,
                    totalIsFinal: self.writeTotalIsFinal
                )
                writtenText += " (\(description))"
            }
        }
        let text =
            "Jobs left: \(ProgressOutput.number(totalPending)) "
            + "| Jobs in progress: \(ProgressOutput.number(inFlight)) "
            + "| Jobs processed: \(ProgressOutput.number(processed)) "
            + "| Average job delta: \(ProgressOutput.number(self.deltaTotal / self.deltaCount)) "
            + "| Job delta (last second): \(ProgressOutput.number(self.deltas.average))"
            + writtenText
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

    /// Record sources written to the output store and print the updated counts.
    mutating func reportWritten(sources: Int, pending: Int, processed: Int) {
        let previous = self.writtenCount ?? 0
        let totalIsFinal = pending == 0
        if self.writeEstimate == nil || (totalIsFinal && !self.writeTotalIsFinal) {
            self.writeEstimate = ProgressEstimate(now: ProcessInfo.processInfo.systemUptime, count: previous)
        }
        self.writeTotalIsFinal = totalIsFinal
        self.writtenCount = previous + sources
        self.report(
            pending: pending,
            inFlight: 0,
            processed: processed,
            force: totalIsFinal && previous + sources >= processed
        )
    }

    /// Finish the progress line before subsequent output.
    @inlinable
    func finish() {
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
