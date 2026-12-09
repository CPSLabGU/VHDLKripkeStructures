/// Errors thrown by stores conforming to ``KripkeStructureStore``.
public enum StorageError: Error {

    /// The input into the storage is invalid.
    case invalidInput(message: String)

    /// The store is corrupted or in an inconsistent state.
    case corruptedStore(message: String)

}
