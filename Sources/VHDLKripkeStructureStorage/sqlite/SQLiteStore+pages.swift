import CSQLite
import Foundation
import VHDLKripkeStructures

/// A stored source and its outgoing edges as undecoded payloads.
package struct SQLiteRawAdjacency: Sendable {
    /// The source node ID.
    package let id: UUID
    /// The encoded source node.
    package let payload: Data
    /// Target node IDs, aligned with `targetPayloads` and `costs`.
    package let targets: [UUID]
    /// Encoded target nodes.
    package let targetPayloads: [Data]
    /// Encoded edge costs.
    package let costs: [Data]
}

/// Indexed keyset pagination without whole-graph collections.
extension SQLiteStore {
    /// The number of nodes in the store.
    public var nodeCount: Int {
        get throws { try self.count("SELECT COUNT(*) FROM nodes") }
    }

    /// The number of edges in the store.
    public var edgeCount: Int {
        get throws { try self.count("SELECT COUNT(*) FROM edges") }
    }

    /// The number of initial nodes in the store.
    public var initialNodeCount: Int {
        get throws { try self.count("SELECT COUNT(*) FROM nodes WHERE initial = 1") }
    }

    /// The minimum energy of any stored edge.
    public var minimumEnergy: ScientificQuantity {
        get throws { try self.minimumCost(\.energy) }
    }

    /// The minimum time of any stored edge.
    public var minimumTime: ScientificQuantity {
        get throws { try self.minimumCost(\.time) }
    }

    private func minimumCost(_ component: KeyPath<Cost, ScientificQuantity>) throws -> ScientificQuantity {
        let database = try self.database
        return try database.statement("SELECT DISTINCT cost FROM edges") { statement in
            var minimum: ScientificQuantity?
            while try database.next(statement) {
                let cost = try self.decoder.decode(Cost.self, from: database.data(statement, column: 0))
                let value = cost[keyPath: component]
                if let current = minimum {
                    if value < current { minimum = value }
                } else {
                    minimum = value
                }
            }
            guard let minimum else {
                throw StorageError.invalidInput(message: "The store has no edges.")
            }
            return minimum
        }
    }

    /// Retrieve the number of edges for a given node.
    public func edgeCount(node: UUID) throws -> Int {
        try self.count("SELECT COUNT(*) FROM edges WHERE source = '\(node.uuidString)'")
    }

    /// Retrieve the number of edges for the given nodes.
    public func edgeCount(nodes: [UUID]) throws -> [Int] {
        try nodes.map { try self.edgeCount(node: $0) }
    }

    /// Read a count from a query that yields one row.
    private func count(_ query: String) throws -> Int {
        let database = try self.database
        return try database.statement(query) { statement in
            guard try database.next(statement) else {
                throw StorageError.corruptedStore(message: "SQLite count query returned no result.")
            }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    /// Read nodes in insertion order.
    public func nodes(after cursor: StoreCursor?, limit: Int) throws -> StorePage<NodeView> {
        try self.readPage(after: cursor, limit: limit, initial: false)
    }

    /// Read node IDs in insertion order after `sequence` without decoding payloads.
    package func nodeIDs(after sequence: Int64, limit: Int) throws -> (ids: [UUID], last: Int64) {
        let database = try self.database
        return try database.statement(
            "SELECT sequence, id FROM nodes WHERE sequence > ? ORDER BY sequence LIMIT ?",
            [.integer(sequence), .integer(Int64(limit))]
        ) { statement in
            var ids: [UUID] = []
            var last = sequence
            while try database.next(statement) {
                last = sqlite3_column_int64(statement, 0)
                ids.append(try database.uuid(statement, column: 1))
            }
            return (ids, last)
        }
    }

    /// Read undecoded sources and adjacency lists in insertion order after `sequence`.
    ///
    /// Targets are returned by stored ID, so callers need no value lookups and can decode payloads
    /// concurrently with ``makeDecoder()``.
    package func rawAdjacency(
        after sequence: Int64,
        limit: Int
    ) throws -> (sources: [SQLiteRawAdjacency], last: Int64) {
        let database = try self.database
        let (rows, last) = try database.statement(
            "SELECT sequence, id, payload FROM nodes WHERE sequence > ? ORDER BY sequence LIMIT ?",
            [.integer(sequence), .integer(Int64(limit))]
        ) { statement in
            var rows: [(id: UUID, payload: Data)] = []
            var last = sequence
            while try database.next(statement) {
                last = sqlite3_column_int64(statement, 0)
                rows.append(
                    (try database.uuid(statement, column: 1), try database.data(statement, column: 2))
                )
            }
            return (rows, last)
        }
        let sources = try rows.map { row in
            try database.statement(
                "SELECT edges.target, nodes.payload, edges.cost FROM edges "
                    + "JOIN nodes ON nodes.id = edges.target WHERE edges.source = ?",
                [.text(row.id.uuidString)]
            ) { statement in
                var targets: [UUID] = []
                var payloads: [Data] = []
                var costs: [Data] = []
                while try database.next(statement) {
                    targets.append(try database.uuid(statement, column: 0))
                    payloads.append(try database.data(statement, column: 1))
                    costs.append(try database.data(statement, column: 2))
                }
                return SQLiteRawAdjacency(
                    id: row.id,
                    payload: row.payload,
                    targets: targets,
                    targetPayloads: payloads,
                    costs: costs
                )
            }
        }
        return (sources, last)
    }

    /// Read initial nodes in insertion order.
    public func initialNodes(after cursor: StoreCursor?, limit: Int) throws -> StorePage<NodeView> {
        try self.readPage(after: cursor, limit: limit, initial: true)
    }

    /// Read complete adjacency lists for at most `limit` nodes, including nodes with no outgoing edges.
    public func edges(after cursor: StoreCursor?, limit: Int) throws -> StorePage<EdgePage> {
        let database = try self.database
        let page = try self.readPage(after: cursor, limit: limit, initial: false)
        return StorePage(
            items: try page.items.map {
                EdgePage(node: $0, edges: try self.readEdges($0.id, database: database))
            },
            nextCursor: page.nextCursor
        )
    }

    /// Read a page and one lightweight lookahead row to determine whether to continue.
    private func readPage(
        after cursor: StoreCursor?,
        limit: Int,
        initial: Bool
    ) throws -> StorePage<NodeView> {
        guard limit > 0 else {
            throw StorageError.invalidInput(message: "Limit must be positive.")
        }
        let database = try self.database
        let sequence = try cursor.map { try self.sequence($0, initial: initial, database: database) } ?? 0
        let predicate = initial ? "initial = 1 AND " : ""
        return try database.statement(
            "SELECT sequence, id, payload FROM nodes WHERE " + predicate
                + "sequence > ? ORDER BY sequence LIMIT ?",
            [.integer(sequence), .integer(Int64(limit))]
        ) { statement in
            var items: [NodeView] = []
            var lastSequence = sequence
            while try database.next(statement) {
                lastSequence = sqlite3_column_int64(statement, 0)
                items.append(
                    NodeView(
                        id: try database.uuid(statement, column: 1),
                        node: try self.decoder.decode(Node.self, from: database.data(statement, column: 2))
                    )
                )
            }
            let more = try database.statement(
                "SELECT 1 FROM nodes WHERE " + predicate + "sequence > ? LIMIT 1",
                [.integer(lastSequence)]
            ) { try database.next($0) }
            return StorePage(items: items, nextCursor: more ? self.cursor(lastSequence) : nil)
        }
    }

    /// Decode and validate the last returned row's sequence number.
    private func sequence(
        _ cursor: StoreCursor,
        initial: Bool,
        database: SQLiteConnection
    ) throws -> Int64 {
        guard cursor.token.count == MemoryLayout<Int64>.size else {
            throw StorageError.invalidInput(message: "Malformed SQLite cursor.")
        }
        let sequence = cursor.token.withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(as: Int64.self)) }
        let predicate = initial ? " AND initial = 1" : ""
        let exists = try database.statement(
            "SELECT 1 FROM nodes WHERE sequence = ?" + predicate,
            [.integer(sequence)]
        ) { try database.next($0) }
        guard sequence > 0, exists else {
            throw StorageError.invalidInput(message: "Cursor points to non-existent data.")
        }
        return sequence
    }

    /// Encode a stable, architecture-independent sequence cursor.
    private func cursor(_ sequence: Int64) -> StoreCursor {
        var value = sequence.littleEndian
        return StoreCursor(token: withUnsafeBytes(of: &value) { Data($0) })
    }
}
