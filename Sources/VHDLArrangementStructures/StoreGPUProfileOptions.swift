import VHDLKripkeStructureStorage

/// Optional diagnostics and SQLite checkpoint experiment for GPU folding.
struct StoreGPUProfileOptions {
    /// Whether cumulative timing reports are enabled.
    let enabled: Bool
    /// Optional automatic checkpoint threshold in SQLite pages.
    let walAutoCheckpointPages: Int?

    /// Parse explicitly requested profiling options.
    init(environment: [String: String]) throws {
        self.enabled = environment["VHDL_KRIPKE_PROFILE"] == "1"
        if let value = environment["VHDL_KRIPKE_WAL_AUTOCHECKPOINT_PAGES"] {
            guard let pages = Int(value), pages > 0, pages <= Int(Int32.max) else {
                throw StorageError.invalidInput(
                    message: "VHDL_KRIPKE_WAL_AUTOCHECKPOINT_PAGES must be a positive 32-bit integer."
                )
            }
            self.walAutoCheckpointPages = pages
        } else {
            self.walAutoCheckpointPages = nil
        }
    }

    /// Apply an explicitly requested threshold only to the output SQLite connection.
    func apply(to output: any KripkeStructureStore) async throws {
        guard let pages = self.walAutoCheckpointPages else { return }
        guard let sqlite = output as? SQLiteStore else {
            throw StorageError.invalidInput(message: "The WAL checkpoint experiment requires SQLite output.")
        }
        try await sqlite.setWALAutoCheckpoint(pages: pages)
    }
}
