import Foundation

/// Wall-clock timings for one successfully committed indexed batch.
package struct SQLiteBatchProfile: Sendable {
    /// Time spent looking up and inserting incoming nodes.
    package var nodeSeconds: TimeInterval = 0
    /// Time spent resolving and inserting adjacency lists.
    package var edgeSeconds: TimeInterval = 0
    /// Time spent opening the transaction.
    package var beginSeconds: TimeInterval = 0
    /// Time spent committing, including any automatic WAL checkpoint.
    package var commitSeconds: TimeInterval = 0
    /// Time spent in the complete transaction, including begin and commit.
    package var transactionSeconds: TimeInterval = 0
}

/// The IDs and optional timings produced by an indexed batch.
package struct SQLiteIndexedBatchResult: Sendable {
    /// Interned node IDs in input order.
    package let ids: [UUID]
    /// Timings, when explicitly requested.
    package let profile: SQLiteBatchProfile?
}
