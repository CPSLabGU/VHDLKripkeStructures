import CSQLite
import Foundation
import VHDLKripkeStructures

/// A stored node row exported without decoding its payload.
struct SQLiteExportNode: Sendable {
    /// The node's UUID text.
    let id: String
    /// The node's stored JSON payload.
    let payload: Data
}

/// A stored edge row exported without decoding its endpoints or cost.
struct SQLiteExportEdge: Sendable {
    /// The source node's UUID text.
    let source: String
    /// The target node's UUID text.
    let target: String
    /// The edge's stored JSON cost.
    let cost: Data
}

/// Export stored identities directly, without node-value lookups or edge target decoding.
extension SQLiteStore {
    /// A decoder matching the store's payload encoding.
    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        return decoder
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

    /// The exact database key for continuing an edge scan, including cost bytes for parallel edges.
    typealias ExportEdgeCursor = (source: String, target: String, cost: Data)

    /// Page transitions in primary-key order, without joining or decoding target nodes.
    func exportEdges(
        after cursor: ExportEdgeCursor?,
        limit: Int
    ) throws -> (items: [SQLiteExportEdge], next: ExportEdgeCursor?) {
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
            return (items, (last.source, last.target, last.cost))
        }
    }
}
