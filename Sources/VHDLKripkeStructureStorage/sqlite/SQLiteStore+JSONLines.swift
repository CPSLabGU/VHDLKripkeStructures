import CSQLite
import Foundation
import VHDLKripkeStructures

/// A stored node row exported without decoding its payload.
@usableFromInline
struct SQLiteExportNode: Sendable {
    /// The node's UUID text.
    @usableFromInline let id: String
    /// The node's stored JSON payload.
    @usableFromInline let payload: Data

    /// Create an export node with its identifier and stored payload.
    @inlinable
    init(id: String, payload: Data) {
        self.id = id
        self.payload = payload
    }

}

/// A stored edge row exported without decoding its endpoints or cost.
@usableFromInline
struct SQLiteExportEdge: Sendable {
    /// The source node's UUID text.
    @usableFromInline let source: String
    /// The target node's UUID text.
    @usableFromInline let target: String
    /// The edge's stored JSON cost.
    @usableFromInline let cost: Data

    /// Create an export edge with its source, target, and stored cost.
    @inlinable
    init(source: String, target: String, cost: Data) {
        self.source = source
        self.target = target
        self.cost = cost
    }
}

/// The exact cursor for continuing an edge scan, including cost bytes for parallel edges.
@usableFromInline
struct SQLiteExportEdgeCursor: Sendable {
    /// The source node's UUID text.
    @usableFromInline let source: String
    /// The target node's UUID text.
    @usableFromInline let target: String
    /// The stored edge cost.
    @usableFromInline let cost: Data

    /// Create an export edge cursor with its source, target, and stored cost.
    @inlinable
    init(source: String, target: String, cost: Data) {
        self.source = source
        self.target = target
        self.cost = cost
    }
}

/// Export stored identities directly, without node-value lookups or edge target decoding.
extension SQLiteStore {
    /// A decoder matching the store's payload encoding.
    @inlinable
    package static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        return decoder
    }

    /// Insert prepared nodes while preserving their serialized identifiers.
    func importNodes(_ records: [SQLiteImportedNode]) throws {
        guard !records.isEmpty else { return }
        let database = try self.database
        try database.transaction {
            for record in records {
                guard
                    try self.lookup(record.prepared.node, hash: record.prepared.hash, database: database)
                        == nil
                else {
                    throw StorageError.invalidInput(message: "Node or UUID already exists in storage.")
                }
                do {
                    try self.insert(record.prepared, id: record.id, database: database)
                } catch let error as SQLiteStoreError where error.code & 0xff == SQLITE_CONSTRAINT {
                    guard try self.contains(record.id, database: database) else { throw error }
                    throw StorageError.invalidInput(message: "Node or UUID already exists in storage.")
                }
            }
        }
    }

    /// Mark each imported node initial, rejecting duplicate initial records.
    func importInitials(_ ids: [UUID]) throws {
        guard !ids.isEmpty else { return }
        let database = try self.database
        try database.transaction {
            for id in ids {
                guard try !self.isInitial(node: id) else {
                    throw StorageError.corruptedStore(message: "Duplicate initial-node record.")
                }
                try database.execute("UPDATE nodes SET initial = 1 WHERE id = ?", [.text(id.uuidString)])
            }
        }
    }

    /// Insert imported edges and reuse encoded cost payloads within the batch.
    func importEdges(_ records: [KripkeStructureEdgeRecord]) throws {
        guard !records.isEmpty else { return }
        let database = try self.database
        try database.transaction {
            var costs: [Cost: Data] = [:]
            for record in records {
                let cost = try costs[record.cost] ?? self.encoder.encode(record.cost)
                costs[record.cost] = cost
                try self.insertEdge(
                    source: record.sourceID.uuidString,
                    target: record.targetID,
                    cost: cost,
                    database: database
                )
            }
        }
    }

    /// Page node rows by insertion sequence.
    func exportNodes(after cursor: Int64?, limit: Int) throws -> (
        items: [SQLiteExportNode], next: Int64?
    ) {
        let database = try self.database
        return try database.statement(
            "SELECT sequence, id, payload FROM nodes WHERE sequence > ? ORDER BY sequence LIMIT ?",
            [.integer(cursor ?? 0), .integer(Int64(limit))]
        ) { statement in
            var items: [SQLiteExportNode] = []
            var last = cursor
            while try database.next(statement) {
                last = sqlite3_column_int64(statement, 0)
                items.append(
                    SQLiteExportNode(
                        id: try database.text(statement, column: 1),
                        payload: try database.data(statement, column: 2)
                    )
                )
            }
            return (items, items.count == limit ? last : nil)
        }
    }

    /// Page initial UUIDs without decoding node payloads.
    func exportInitials(
        after cursor: Int64?,
        limit: Int
    ) throws -> (items: [String], next: Int64?) {
        let database = try self.database
        return try database.statement(
            "SELECT sequence, id FROM nodes WHERE initial = 1 AND sequence > ? ORDER BY sequence LIMIT ?",
            [.integer(cursor ?? 0), .integer(Int64(limit))]
        ) { statement in
            var items: [String] = []
            var last = cursor
            while try database.next(statement) {
                last = sqlite3_column_int64(statement, 0)
                items.append(try database.text(statement, column: 1))
            }
            return (items, items.count == limit ? last : nil)
        }
    }

    /// Page transitions in primary-key order, without joining or decoding target nodes.
    func exportEdges(
        after cursor: SQLiteExportEdgeCursor?,
        limit: Int
    ) throws -> (items: [SQLiteExportEdge], next: SQLiteExportEdgeCursor?) {
        let database = try self.database
        let order = " ORDER BY source, target, cost LIMIT ?"
        var sql = "SELECT source, target, cost FROM edges"
        var values: [SQLiteValue] = []
        if let cursor {
            sql += " WHERE (source, target, cost) > (?, ?, ?)"
            values = [.text(cursor.source), .text(cursor.target), .blob(cursor.cost)]
        }
        values.append(.integer(Int64(limit)))
        return try database.statement(sql + order, values) { statement in
            var items: [SQLiteExportEdge] = []
            while try database.next(statement) {
                items.append(
                    SQLiteExportEdge(
                        source: try database.text(statement, column: 0),
                        target: try database.text(statement, column: 1),
                        cost: try database.data(statement, column: 2)
                    )
                )
            }
            guard items.count == limit, let last = items.last else { return (items, nil) }
            return (items, SQLiteExportEdgeCursor(source: last.source, target: last.target, cost: last.cost))
        }
    }
}
