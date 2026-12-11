import Foundation

/// An edge endpoint already stored or supplied in the current batch's node array.
@usableFromInline
package enum SQLiteBatchEndpoint: Sendable {
    /// An existing node identifier.
    case stored(UUID)
    /// An index into the batch's new node array.
    case incoming(Int)
}
