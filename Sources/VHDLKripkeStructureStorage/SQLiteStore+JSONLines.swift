import CSQLite
import Foundation
import VHDLKripkeStructures

/// Export stored identities directly, without node-value lookups or edge target decoding.
extension SQLiteStore {
    /// Page node records by insertion sequence.
    func exportNodes(after cursor: Int64?, limit: Int) throws -> (
        items: [KripkeStructureNodeRecord], next: Int64?
    ) {
        let database = try self.database
        return try database.statement(
            "SELECT sequence, id, payload FROM nodes WHERE sequence > ? ORDER BY sequence LIMIT ?",
            [.integer(cursor ?? 0), .integer(Int64(limit))]
        ) { statement in
            var items: [KripkeStructureNodeRecord] = []
            var last = cursor
            while try database.next(statement) {
                last = sqlite3_column_int64(statement, 0)
                let id = try database.uuid(statement, column: 1)
                let node = try self.decoder.decode(Node.self, from: database.data(statement, column: 2))
                items.append(KripkeStructureNodeRecord(type: "node", id: id, node: node))
            }
            return (items, items.count == limit ? last : nil)
        }
    }

    /// Page initial UUIDs without decoding node payloads.
    func exportInitials(
        after cursor: Int64?,
        limit: Int
    ) throws -> (items: [KripkeStructureInitialRecord], next: Int64?) {
        let database = try self.database
        return try database.statement(
            "SELECT sequence, id FROM nodes WHERE initial = 1 AND sequence > ? ORDER BY sequence LIMIT ?",
            [.integer(cursor ?? 0), .integer(Int64(limit))]
        ) { statement in
            var items: [KripkeStructureInitialRecord] = []
            var last = cursor
            while try database.next(statement) {
                last = sqlite3_column_int64(statement, 0)
                items.append(
                    KripkeStructureInitialRecord(
                        type: "initial",
                        nodeID: try database.uuid(statement, column: 1)
                    )
                )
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
    ) throws -> (items: [KripkeStructureEdgeRecord], next: ExportEdgeCursor?) {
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
            var items: [KripkeStructureEdgeRecord] = []
            var last: ExportEdgeCursor?
            while try database.next(statement) {
                let source = try database.uuid(statement, column: 0)
                let target = try database.uuid(statement, column: 1)
                let cost = try database.data(statement, column: 2)
                items.append(
                    KripkeStructureEdgeRecord(
                        type: "edge",
                        sourceID: source,
                        targetID: target,
                        cost: try self.decoder.decode(Cost.self, from: cost)
                    )
                )
                if items.count == limit,
                    let sourceText = sqlite3_column_text(statement, 0),
                    let targetText = sqlite3_column_text(statement, 1)
                {
                    last = (String(cString: sourceText), String(cString: targetText), cost)
                }
            }
            return (items, last)
        }
    }
}
