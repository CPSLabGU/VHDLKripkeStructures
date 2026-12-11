import VHDLKripkeStructureStorage
import VHDLMachines

/// Store-to-store arrangement graph construction.
extension Arrangement {
    /// Build a combined graph without creating an in-memory Kripke structure.
    ///
    /// Component stores must remain immutable and must not share physical storage with the output.
    /// The output requires exclusive access and is reset before construction. Failure or cancellation
    /// may leave a partial graph. Frontier and compact traversal bookkeeping remain in memory.
    /// - Parameters:
    ///   - componentStores: Component graphs keyed by machine instance.
    ///   - store: The destination graph store.
    ///   - engine: The execution engine.
    public func buildKripkeStructure<Store: KripkeStructureStore>(
        componentStores: [LLFSMInstance: any KripkeStructureStore],
        into store: Store,
        engine: Engine = .default
    ) async throws {
        let processor = StoreJobProcessor(arrangement: self, components: componentStores, output: store)
        try await processor.run(engine: engine)
    }
}
