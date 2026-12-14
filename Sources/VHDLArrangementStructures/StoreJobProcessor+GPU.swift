#if canImport(Metal)
import Metal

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
        guard
            var input = try await StoreGPUInput.prepare(
                arrangement: self.arrangement,
                components: self.components,
                progress: { stage, done, total in
                    await self.reportGPUPreparation(stage: stage, done: done, total: total)
                }
            )
        else {
            self.progress.phase("Arrangement exceeds GPU key limits; falling back to CPU.")
            return false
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
        self.progress.phase("Exploring on the GPU...")
        input.releaseShaderTables()
        let sink = StoreGPUOutput(
            arrangement: self.arrangement,
            components: self.components,
            input: input,
            output: self.output
        )
        try await expander.exploreStreaming(
            initialKeys: keys,
            isolation: self,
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
        return true
    }
}
#endif
