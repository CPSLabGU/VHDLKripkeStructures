#if canImport(Metal)
import Foundation
import Metal
import VHDLKripkeStructureStorage

/// GPU exploration for the independent store-only processor.
extension StoreJobProcessor {
    /// Attempt GPU folding without changing the pending CPU jobs if preparation is unsupported.
    func expandGPU(pending: [PendingJob]) async throws -> Bool {
        guard !pending.isEmpty else { return true }
        guard MTLCreateSystemDefaultDevice() != nil else {
            self.progress.phase("No Metal device available; falling back to CPU.")
            return false
        }
        self.progress.phase("Preparing GPU tables...")
        let options = try StoreGPUProfileOptions(environment: ProcessInfo.processInfo.environment)
        guard
            var input = try await StoreGPUInput.prepare(
                arrangement: self.arrangement,
                components: self.components,
                profile: options.enabled,
                progress: { stage, done, total in
                    await self.reportGPUPreparation(stage: stage, done: done, total: total)
                }
            )
        else {
            self.progress.phase("Arrangement exceeds GPU key limits; falling back to CPU.")
            return false
        }
        if let measurements = input.preparationProfile {
            ProgressOutput.log(measurements.description)
        }
        self.progress.phase("Compiling GPU kernels...")
        guard let expander = GPUFrontierExpander(storeInput: input) else {
            self.progress.phase("GPU kernel setup failed; falling back to CPU.")
            return false
        }
        let keys = pending.compactMap { input.key(ids: $0.componentIDs) }
        guard keys.count == pending.count else {
            self.progress.phase("Initial nodes cannot be packed for the GPU; falling back to CPU.")
            return false
        }
        if let pages = options.walAutoCheckpointPages {
            try await options.apply(to: self.output)
            self.progress.phase("SQLite automatic WAL checkpoint threshold set to \(pages) pages.")
        }
        self.progress.phase("Exploring on the GPU...")
        input.releaseShaderTables()
        let sink = StoreGPUOutput(
            arrangement: self.arrangement,
            components: self.components,
            input: input,
            output: self.output,
            profile: options.enabled
        )
        try await expander.exploreStreaming(
            initialKeys: keys,
            isolation: self,
            batchLimits: self.output is SQLiteStore ? .sqlite : .standard,
            progress: { self.reportGPUProgress(pending: $0, processed: $1) },
            beginWrite: { reason, total, pending, processed in
                self.progress.beginWrite(reason: reason, total: total, pending: pending, processed: processed)
            },
            resumeExploration: { pending, processed in
                self.progress.report(pending: pending, inFlight: 0, processed: processed, force: true)
            },
            sink: { batch in
                try await sink.write(batch)
                self.progress.reportWritten(sources: batch.sources.count)
            }
        )
        await sink.reportProfile(force: true)
        return true
    }
}
#endif
