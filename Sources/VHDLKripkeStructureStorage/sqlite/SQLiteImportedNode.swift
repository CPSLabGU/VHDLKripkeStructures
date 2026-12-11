import Foundation

/// A node record prepared for batch import with its source identifier.
@usableFromInline
struct SQLiteImportedNode: Sendable {
    /// The identifier from the source JSON Lines file.
    @usableFromInline let id: UUID
    /// The node and its prepared storage representation.
    @usableFromInline let prepared: SQLitePreparedNode

    /// Create an imported node record.
    /// - Parameters:
    ///   - id: The identifier from the source JSON Lines file.
    ///   - prepared: The node and its prepared storage representation.
    @inlinable
    init(id: UUID, prepared: SQLitePreparedNode) {
        self.id = id
        self.prepared = prepared
    }
}
