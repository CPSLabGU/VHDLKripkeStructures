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
        self.progress.phase("Reading component node IDs for GPU tables...")
        guard
            var input = try await StoreGPUInput.prepare(
                arrangement: self.arrangement,
                components: self.components,
                progress: { encoded, total in
                    await self.reportGPUPreparation(encoded: encoded, total: total)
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
            progress: { pending, processed in
                self.reportGPUProgress(pending: pending, processed: processed)
            },
            sink: { batch in
                try await sink.write(batch)
                self.reportGPUWrite(batch)
            }
        )
        return true
    }
}
#endif
