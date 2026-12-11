import Foundation

/// A node record prepared for batch import with its source identifier.
@usableFromInline
struct SQLiteImportedNode: Sendable {
    /// The identifier from the source JSON Lines file.
    @usableFromInline let id: UUID
    /// The node and its prepared storage representation.
    @usableFromInline let prepared: SQLitePreparedNode
}
