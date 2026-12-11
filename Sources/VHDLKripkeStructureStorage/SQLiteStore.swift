import CSQLite
import Foundation
import VHDLKripkeStructures

/// An edge endpoint already stored or supplied in the current batch's node array.
package enum SQLiteBatchEndpoint: Sendable {
    /// An existing node identifier.
    case stored(UUID)
    /// An index into the batch's new node array.
    case incoming(Int)
}

/// A node with its identity hash and stored payload computed ahead of insertion.
package struct SQLitePreparedNode: Sendable {
    /// The node value used to confirm hash matches.
    package let node: Node
    /// The indexed identity hash.
    package let hash: Int64
    /// The stored JSON payload.
    package let payload: Data

    /// Prepare a node with an encoder from ``SQLiteStore/makeEncoder()``.
    package init(node: Node, encoder: JSONEncoder) throws {
        self.node = node
        self.hash = try SQLiteStore.hash(node, encoder: encoder)
        self.payload = try encoder.encode(node)
    }
}

struct SQLiteImportedNode: Sendable {
    let id: UUID
    let prepared: SQLitePreparedNode
}

/// A disk-backed graph store with atomic writes and bounded, indexed reads.
public actor SQLiteStore: KripkeStructureStore {
    /// The connection, absent after explicit closure.
    private var connection: SQLiteConnection?
    /// The encoder used for model payloads and deterministic lookup keys.
    let encoder: JSONEncoder
    /// The decoder used for stored model payloads.
    let decoder: JSONDecoder
    /// Generates increasing node IDs so index inserts append instead of landing on random pages.
    private var identifiers = SequentialUUIDGenerator()

    /// Obtain the open connection, rejecting operations after closure.
    var database: SQLiteConnection {
        get throws {
            guard let connection else {
                throw StorageError.invalidInput(message: "SQLite store is closed.")
            }
            return connection
        }
    }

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

    private func count(_ query: String) throws -> Int {
        let database = try self.database
        return try database.statement(query) { statement in
            guard try database.next(statement) else {
                throw StorageError.corruptedStore(message: "SQLite count query returned no result.")
            }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    /// Open a SQLite store, starting with an empty graph unless requested otherwise.
    ///
    /// A nil URL creates an ephemeral SQLite database in memory. Existing files must be databases
    /// created by this store. Opening does not resume arrangement traversal.
    /// Databases from older store versions are rebuilt when `reset` is true and rejected otherwise.
    /// - Parameters:
    ///   - fileURL: The database file URL, or nil for an in-memory SQLite database.
    ///   - reset: Whether to clear an existing graph when opening the database.
    ///   - cacheSize: The SQLite page cache size in bytes.
    public init(fileURL: URL? = nil, reset: Bool = true, cacheSize: Int = 256 * 1024 * 1024) throws {
        if let fileURL, !fileURL.isFileURL {
            throw StorageError.invalidInput(message: "A file URL is required.")
        }
        let database = try SQLiteConnection(path: fileURL?.path ?? ":memory:", cacheSize: cacheSize)
        try Self.configure(database, reset: reset)
        self.encoder = Self.makeEncoder()
        self.decoder = Self.makeDecoder()
        self.connection = database
    }

    /// An encoder producing the store's payloads and identity keys; create one per concurrent worker.
    package static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        return encoder
    }

    /// Construct a store from a versioned JSON Lines graph file.
    ///
    /// The file is decoded incrementally and retains its serialized node IDs.
    /// - Parameters:
    ///   - contentsOfJSONLines: URL of a JSON Lines file produced by
    /// ``KripkeStructureStore/writeJSONLines(to:encoder:pageSize:)``.
    ///   - decoder: Decoder used for each record.
    /// - Throws: An error if the URL cannot be read or the file is malformed or unsupported.
    public init(
        contentsOfJSONLines fileURL: URL,
        decoder: JSONDecoder = JSONDecoder(),
        fileURL db: URL? = nil,
        reset: Bool = true,
    ) async throws {
        try self.init(fileURL: db, reset: reset)
        try await KripkeStructureStoreJSONLinesImporter.load(from: fileURL, into: self, decoder: decoder)
    }

    /// Validate ownership and schema version before creating or resetting a database.
    private static func configure(_ database: SQLiteConnection, reset: Bool) throws {
        let application = try database.statement("PRAGMA application_id") {
            _ = try database.next($0)
            return sqlite3_column_int64($0, 0)
        }
        let version = try database.statement("PRAGMA user_version") {
            _ = try database.next($0)
            return sqlite3_column_int64($0, 0)
        }
        if application == 0, version == 0 {
            let occupied = try database.statement(
                "SELECT 1 FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' LIMIT 1"
            ) { try database.next($0) }
            guard !occupied else {
                throw StorageError.invalidInput(message: "The file is not a SQLiteStore database.")
            }
            try database.transaction { try Self.createSchema(database) }
        } else if application == 1_263_752_241, version == 1, reset {
            try database.transaction {
                try database.execute("DROP TABLE IF EXISTS edges")
                try database.execute("DROP TABLE IF EXISTS nodes")
                try Self.createSchema(database)
            }
        } else if application != 1_263_752_241 || version != 2 {
            throw StorageError.corruptedStore(message: "Unsupported SQLiteStore database schema.")
        }
        try database.execute("SELECT sequence, id, identity, payload, initial FROM nodes LIMIT 0")
        try database.execute("SELECT source, target, cost FROM edges LIMIT 0")
        if reset { try database.transaction { try Self.clear(database) } }
    }

    /// Delete edges before nodes so foreign-key checks never scan the unindexed edge targets.
    private static func clear(_ database: SQLiteConnection) throws {
        try database.execute("DELETE FROM edges")
        try database.execute("DELETE FROM nodes")
    }

    /// Create the versioned graph tables and their bounded-read indexes.
    private static func createSchema(_ database: SQLiteConnection) throws {
        try database.execute(
            "CREATE TABLE nodes(sequence INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, "
                + "identity INTEGER NOT NULL, payload BLOB NOT NULL, initial INTEGER NOT NULL DEFAULT 0)"
        )
        try database.execute("CREATE INDEX node_identity ON nodes(identity)")
        try database.execute("CREATE INDEX initial_nodes ON nodes(initial, sequence)")
        try database.execute(
            "CREATE TABLE edges(source TEXT NOT NULL REFERENCES nodes(id) ON DELETE CASCADE, "
                + "target TEXT NOT NULL REFERENCES nodes(id) ON DELETE CASCADE, cost BLOB NOT NULL, "
                + "PRIMARY KEY(source, target, cost)) WITHOUT ROWID"
        )
        try database.execute("PRAGMA application_id = 1263752241")
        try database.execute("PRAGMA user_version = 2")
    }

    /// Close the database and release its prepared statements. Repeated closure is harmless.
    public func close() {
        self.connection = nil
    }

    /// Intern a node by value and return its UUID.
    public func addNode(node: Node) throws -> UUID {
        let database = try self.database
        return try database.transaction { try self.intern(node, database: database) }
    }

    /// Insert a node with an unused, caller-supplied UUID.
    public func addNode(node: Node, withID id: UUID) throws {
        let database = try self.database
        try database.transaction {
            guard try self.lookup(node, database: database) == nil,
                try !self.contains(id, database: database)
            else {
                throw StorageError.invalidInput(message: "Node or UUID already exists in storage.")
            }
            try self.insert(node, id: id, database: database)
        }
    }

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

    /// Atomically intern nodes, preserving input order and repeated values.
    public func addNodes(nodes: [Node]) throws -> [UUID] {
        let database = try self.database
        return try database.transaction {
            try nodes.map { try self.intern($0, database: database) }
        }
    }

    /// Atomically register source nodes and their edges, returning source IDs in input order.
    public func addNodesAndEdges(nodes: [Node], edges: [[Edge]]) throws -> [UUID] {
        guard nodes.count == edges.count, Set(nodes).count == nodes.count else {
            throw StorageError.invalidInput(message: "Source nodes must be unique and match the edge arrays.")
        }
        let database = try self.database
        return try database.transaction {
            let ids = try nodes.map { try self.intern($0, database: database) }
            for (id, edgeList) in zip(ids, edges) {
                _ = try self.insertEdges(edgeList, source: id, database: database)
            }
            return ids
        }
    }

    /// Intern incoming nodes and insert UUID-based adjacency lists in one transaction.
    /// Returns the incoming nodes' UUIDs in input order, including equal node values.
    package func addIndexedBatch(
        nodes: [SQLitePreparedNode],
        adjacency: [(source: SQLiteBatchEndpoint, targets: [SQLiteBatchEndpoint], cost: Cost)]
    ) throws -> [UUID] {
        let database = try self.database
        return try database.transaction {
            let ids = try nodes.map { try self.intern($0, database: database) }
            func resolve(_ endpoint: SQLiteBatchEndpoint) throws -> UUID {
                switch endpoint {
                case .stored(let id):
                    return id
                case .incoming(let index):
                    guard ids.indices.contains(index) else {
                        throw StorageError.invalidInput(message: "Invalid incoming node index.")
                    }
                    return ids[index]
                }
            }
            var encodedCosts: [Cost: Data] = [:]
            for list in adjacency {
                let source = try resolve(list.source).uuidString
                let cost = try encodedCosts[list.cost] ?? self.encoder.encode(list.cost)
                encodedCosts[list.cost] = cost
                for target in list.targets {
                    try self.insertEdge(
                        source: source,
                        target: resolve(target),
                        cost: cost,
                        database: database
                    )
                }
            }
            return ids
        }
    }

    /// Append distinct edges, interning targets and returning one UUID per input edge.
    public func addEdges(node: UUID, edges: [Edge]) throws -> [UUID] {
        let database = try self.database
        return try database.transaction {
            try self.require(node, database: database)
            return try self.insertEdges(edges, source: node, database: database)
        }
    }

    /// Atomically append edges, preserving the grouping and order of target IDs.
    public func addEdges(nodes: [UUID], edges: [[Edge]]) throws -> [[UUID]] {
        guard nodes.count == edges.count, Set(nodes).count == nodes.count else {
            throw StorageError.invalidInput(message: "Source IDs must be unique and match the edge arrays.")
        }
        let database = try self.database
        return try database.transaction {
            for id in nodes { try self.require(id, database: database) }
            return try zip(nodes, edges)
                .map {
                    try self.insertEdges($0.1, source: $0.0, database: database)
                }
        }
    }

    /// Read a complete, unordered adjacency list; an unknown source has no edges.
    public func edges(node: UUID) throws -> [Edge] {
        try self.readEdges(node, database: self.database)
    }

    /// Read adjacency lists in requested source order.
    public func edges(nodes: [UUID]) throws -> [[Edge]] {
        let database = try self.database
        return try nodes.map { try self.readEdges($0, database: database) }
    }

    /// Test node membership using value equality.
    public func exists(node: Node) throws -> Bool {
        try self.lookup(node, database: self.database) != nil
    }

    /// Find the UUID of a value-equal node.
    public func id(node: Node) throws -> UUID? {
        try self.lookup(node, database: self.database)
    }

    /// Look up UUIDs in requested node order.
    public func ids(nodes: [Node]) throws -> [UUID?] {
        let database = try self.database
        return try nodes.map { try self.lookup($0, database: database) }
    }

    /// Retrieve nodes in requested UUID order, rejecting missing IDs.
    public func nodes(ids: [UUID]) throws -> [Node] {
        let database = try self.database
        return try ids.map { id in
            try database.statement("SELECT payload FROM nodes WHERE id = ?", [.text(id.uuidString)]) {
                guard try database.next($0) else {
                    throw StorageError.invalidInput(message: "Node does not exist in storage.")
                }
                return try self.decoder.decode(Node.self, from: database.data($0, column: 0))
            }
        }
    }

    /// Check whether a registered node is initial.
    public func isInitial(node: UUID) throws -> Bool {
        let database = try self.database
        return try database.statement("SELECT initial FROM nodes WHERE id = ?", [.text(node.uuidString)]) {
            guard try database.next($0) else {
                throw StorageError.invalidInput(message: "Node does not exist in storage.")
            }
            return sqlite3_column_int64($0, 0) != 0
        }
    }

    /// Atomically merge a graph, preserving existing UUIDs, edges, and initial markers.
    public func load(structure: KripkeStructure) throws {
        let database = try self.database
        try database.transaction {
            for node in structure.nodes {
                let id = try self.intern(node, database: database)
                if structure.initialStates.contains(node) {
                    try database.execute("UPDATE nodes SET initial = 1 WHERE id = ?", [.text(id.uuidString)])
                }
            }
            for source in structure.edges.keys {
                guard try self.lookup(source, database: database) != nil else {
                    throw StorageError.invalidInput(message: "Kripke structure has malformed data!")
                }
            }
            for (source, edges) in structure.edges {
                guard let id = try self.lookup(source, database: database) else {
                    throw StorageError.invalidInput(message: "Kripke structure has malformed data!")
                }
                _ = try self.insertEdges(edges, source: id, database: database)
            }
        }
    }

    /// Idempotently mark a registered node initial.
    public func makeInitial(node: UUID) throws {
        try self.makeInitial(nodes: [node])
    }

    /// Atomically mark registered nodes initial.
    public func makeInitial(nodes: [UUID]) throws {
        let database = try self.database
        try database.transaction {
            for id in nodes { try self.require(id, database: database) }
            for id in nodes {
                try database.execute("UPDATE nodes SET initial = 1 WHERE id = ?", [.text(id.uuidString)])
            }
        }
    }

    /// Clear all graph data atomically without removing the database schema.
    public func reset() throws {
        let database = try self.database
        try database.transaction { try Self.clear(database) }
    }

    /// Stream lookup candidates from the index and confirm exact model equality.
    private func lookup(_ node: Node, database: SQLiteConnection) throws -> UUID? {
        try self.lookup(node, hash: self.hash(node), database: database)
    }

    /// Find a value-equal node among rows sharing a precomputed identity hash.
    private func lookup(_ node: Node, hash: Int64, database: SQLiteConnection) throws -> UUID? {
        try database.statement(
            "SELECT id, payload FROM nodes WHERE identity = ?",
            [.integer(hash)]
        ) {
            while try database.next($0) {
                let candidate = try self.decoder.decode(Node.self, from: database.data($0, column: 1))
                if candidate == node { return try database.uuid($0, column: 0) }
            }
            return nil
        }
    }

    /// Intern a node within the current transaction.
    private func intern(_ node: Node, database: SQLiteConnection) throws -> UUID {
        try self.intern(SQLitePreparedNode(node: node, encoder: self.encoder), database: database)
    }

    /// Intern a prepared node, reusing its hash for both the lookup and the insert.
    private func intern(_ prepared: SQLitePreparedNode, database: SQLiteConnection) throws -> UUID {
        if let id = try self.lookup(prepared.node, hash: prepared.hash, database: database) { return id }
        let id = self.identifiers.next()
        try self.insert(prepared, id: id, database: database)
        return id
    }

    /// Store a node's original payload and indexed identity.
    private func insert(_ node: Node, id: UUID, database: SQLiteConnection) throws {
        try self.insert(SQLitePreparedNode(node: node, encoder: self.encoder), id: id, database: database)
    }

    /// Store a prepared node's payload and indexed identity.
    private func insert(_ prepared: SQLitePreparedNode, id: UUID, database: SQLiteConnection) throws {
        try database.execute(
            "INSERT INTO nodes(id, identity, payload) VALUES (?, ?, ?)",
            [.text(id.uuidString), .integer(prepared.hash), .blob(prepared.payload)]
        )
    }

    /// Append unique edges using UUID references rather than nested target payloads.
    private func insertEdges(_ edges: [Edge], source: UUID, database: SQLiteConnection) throws -> [UUID] {
        try edges.map { edge in
            let target = try self.intern(edge.target, database: database)
            try self.insertEdge(
                source: source.uuidString,
                target: target,
                cost: self.encoder.encode(edge.cost),
                database: database
            )
            return target
        }
    }

    /// Write an edge by UUID, letting foreign keys validate endpoints and the primary key deduplicate.
    private func insertEdge(source: String, target: UUID, cost: Data, database: SQLiteConnection) throws {
        try database.execute(
            "INSERT INTO edges(source, target, cost) VALUES (?, ?, ?) ON CONFLICT(source, target, cost) DO NOTHING",
            [.text(source), .text(target.uuidString), .blob(cost)]
        )
    }

    /// Read targets through the node table, decoding one complete source list.
    func readEdges(_ source: UUID, database: SQLiteConnection) throws -> [Edge] {
        try database.statement(
            "SELECT nodes.payload, edges.cost FROM edges JOIN nodes ON nodes.id = edges.target "
                + "WHERE edges.source = ?",
            [.text(source.uuidString)]
        ) { statement in
            var result: [Edge] = []
            while try database.next(statement) {
                result.append(
                    Edge(
                        target: try self.decoder.decode(Node.self, from: database.data(statement, column: 0)),
                        cost: try self.decoder.decode(Cost.self, from: database.data(statement, column: 1))
                    )
                )
            }
            return result
        }
    }

    /// Test UUID membership using the unique ID index.
    private func contains(_ id: UUID, database: SQLiteConnection) throws -> Bool {
        try database.statement("SELECT 1 FROM nodes WHERE id = ?", [.text(id.uuidString)]) {
            try database.next($0)
        }
    }

    /// Validate an edge source or initial-node reference before mutation.
    private func require(_ id: UUID, database: SQLiteConnection) throws {
        guard try self.contains(id, database: database) else {
            throw StorageError.invalidInput(message: "Node does not exist in storage.")
        }
    }
}
