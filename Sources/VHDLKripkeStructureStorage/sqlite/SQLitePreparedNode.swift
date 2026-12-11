import Foundation
import VHDLKripkeStructures

/// A node with its identity hash and stored payload computed ahead of insertion.
@usableFromInline
package struct SQLitePreparedNode: Sendable {
    /// The node value used to confirm hash matches.
    @usableFromInline package let node: Node
    /// The indexed identity hash.
    @usableFromInline package let hash: Int64
    /// The stored JSON payload.
    @usableFromInline package let payload: Data

    /// Prepare a node with an encoder from ``SQLiteStore/makeEncoder()``.
    package init(node: Node, encoder: JSONEncoder) throws {
        self.node = node
        self.hash = try SQLiteStore.hash(node, encoder: encoder)
        self.payload = try encoder.encode(node)
    }
}
