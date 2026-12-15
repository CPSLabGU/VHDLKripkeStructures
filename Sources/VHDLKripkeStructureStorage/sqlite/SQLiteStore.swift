import CSQLite
import Foundation
import VHDLKripkeStructures

// swiftlint:disable file_length

/// A disk-backed graph store with atomic writes and bounded, indexed reads.
public actor SQLiteStore: KripkeStructureStore {
    /// The connection, absent after explicit closure.
    private var connection: SQLiteConnection?
    /// The backing file, absent for an in-memory store.
    private let fileURL: URL?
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
        self.fileURL = fileURL
        self.connection = database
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

    /// An encoder producing the store's payloads and identity keys; create one per concurrent worker.
    @inlinable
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

    /// Close the database and release its prepared statements.
    ///
    /// Repeated closure is harmless.
    public func close() {
        self.connection = nil
    }

    /// Intern a node by value and return its UUID.
    @discardableResult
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

    /// Atomically intern nodes, preserving input order and repeated values.
    @discardableResult
    public func addNodes(nodes: [Node]) throws -> [NodeView] {
        let database = try self.database
        return try database.transaction {
            try nodes.map { NodeView(id: try self.intern($0, database: database), node: $0) }
        }
    }

    /// Atomically register source nodes and their edges, returning source IDs in input order.
    @discardableResult
    public func addNodesAndEdges(nodes: [Node], edges: [[Edge]]) throws -> [NodeView] {
        guard nodes.count == edges.count, Set(nodes).count == nodes.count else {
            throw StorageError.invalidInput(message: "Source nodes must be unique and match the edge arrays.")
        }
        let database = try self.database
        return try database.transaction {
            let ids = try nodes.map { try self.intern($0, database: database) }
            for (id, edgeList) in zip(ids, edges) {
                _ = try self.insertEdges(edgeList, source: id, database: database)
            }
            return zip(ids, nodes).map { NodeView(id: $0, node: $1) }
        }
    }

    /// Intern incoming nodes and insert UUID-based adjacency lists in one transaction.
    ///
    /// Returns the incoming nodes' UUIDs in input order, including equal node values.
    package func addIndexedBatch(
        nodes: [SQLitePreparedNode],
        adjacency: [SQLiteBatchAdjacency],
        profile: Bool = false
    ) throws -> SQLiteIndexedBatchResult {
        let database = try self.database
        let started = profile ? ProcessInfo.processInfo.systemUptime : 0
        var timings = SQLiteBatchProfile()
        let recordTransaction: ((TimeInterval, TimeInterval) -> Void)?
        if profile {
            recordTransaction = { begin, commit in
                timings.beginSeconds = begin
                timings.commitSeconds = commit
            }
        } else {
            recordTransaction = nil
        }
        let ids = try database.transaction(profile: recordTransaction) {
            let nodeStarted = profile ? ProcessInfo.processInfo.systemUptime : 0
            let ids = try nodes.map { try self.intern($0, database: database) }
            if profile { timings.nodeSeconds = ProcessInfo.processInfo.systemUptime - nodeStarted }
            let edgeStarted = profile ? ProcessInfo.processInfo.systemUptime : 0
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
            if profile { timings.edgeSeconds = ProcessInfo.processInfo.systemUptime - edgeStarted }
            return ids
        }
        if profile { timings.transactionSeconds = ProcessInfo.processInfo.systemUptime - started }
        return SQLiteIndexedBatchResult(ids: ids, profile: profile ? timings : nil)
    }

    /// Return the current database and WAL file sizes, or nil for an in-memory store.
    package func fileSizes() throws -> (database: UInt64, wal: UInt64)? {
        _ = try self.database
        guard let fileURL else { return nil }
        let manager = FileManager.default
        func size(_ url: URL) throws -> UInt64 {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            guard let value = attributes[.size] as? NSNumber else {
                throw StorageError.corruptedStore(message: "Cannot determine SQLite file size.")
            }
            return value.uint64Value
        }
        let wal = URL(fileURLWithPath: fileURL.path + "-wal")
        let walSize: UInt64
        do {
            walSize = try size(wal)
        } catch let error as CocoaError
        where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            walSize = 0
        }
        return (try size(fileURL), walSize)
    }

    /// Set the connection's automatic checkpoint threshold without changing synchronous mode.
    package func setWALAutoCheckpoint(pages: Int) throws {
        guard pages > 0, pages <= Int(Int32.max) else {
            throw StorageError.invalidInput(message: "WAL checkpoint threshold must be a positive 32-bit integer.")
        }
        let database = try self.database
        try database.execute("PRAGMA wal_autocheckpoint = \(pages)")
    }

    /// Read the connection's automatic checkpoint threshold and database page size.
    package func walCheckpointSettings() throws -> (pages: Int64, pageSize: Int64) {
        let database = try self.database
        func read(_ pragma: String) throws -> Int64 {
            try database.statement(pragma) {
                guard try database.next($0) else {
                    throw StorageError.corruptedStore(message: "SQLite checkpoint setting is missing.")
                }
                return sqlite3_column_int64($0, 0)
            }
        }
        return (try read("PRAGMA wal_autocheckpoint"), try read("PRAGMA page_size"))
    }

    /// Append distinct edges, interning targets and returning one UUID per input edge.
    @discardableResult
    public func addEdges(node: UUID, edges: [Edge]) throws -> [NodeView] {
        let database = try self.database
        return try database.transaction {
            try self.require(node, database: database)
            return try self.insertEdges(edges, source: node, database: database)
        }
    }

    /// Atomically append edges, preserving the grouping and order of target IDs.
    @discardableResult
    public func addEdges(nodes: [UUID], edges: [[Edge]]) throws -> [[NodeView]] {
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

    /// Stream lookup candidates from the index and confirm exact model equality.
    private func lookup(_ node: Node, database: SQLiteConnection) throws -> UUID? {
        try self.lookup(node, hash: self.hash(node), database: database)
    }

    /// Find a value-equal node among rows sharing a precomputed identity hash.
    func lookup(_ node: Node, hash: Int64, database: SQLiteConnection) throws -> UUID? {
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
    func insert(_ prepared: SQLitePreparedNode, id: UUID, database: SQLiteConnection) throws {
        try database.execute(
            "INSERT INTO nodes(id, identity, payload) VALUES (?, ?, ?)",
            [.text(id.uuidString), .integer(prepared.hash), .blob(prepared.payload)]
        )
    }

    /// Append unique edges using UUID references rather than nested target payloads.
    private func insertEdges(_ edges: [Edge], source: UUID, database: SQLiteConnection) throws -> [NodeView] {
        try edges.map { edge in
            let target = try self.intern(edge.target, database: database)
            try self.insertEdge(
                source: source.uuidString,
                target: target,
                cost: self.encoder.encode(edge.cost),
                database: database
            )
            return NodeView(id: target, node: edge.target)
        }
    }

    /// Write an edge by UUID, letting foreign keys validate endpoints and the primary key deduplicate.
    func insertEdge(source: String, target: UUID, cost: Data, database: SQLiteConnection) throws {
        let query =
            "INSERT INTO edges(source, target, cost) VALUES (?, ?, ?) "
            + "ON CONFLICT(source, target, cost) DO NOTHING"
        try database.execute(
            query,
            [.text(source), .text(target.uuidString), .blob(cost)]
        )
    }

    /// Read targets through the node table, decoding one complete source list.
    func readEdges(_ source: UUID, database: SQLiteConnection) throws -> [EdgeView] {
        try database.statement(
            "SELECT edges.target, nodes.payload, edges.cost FROM edges JOIN nodes ON nodes.id = edges.target "
                + "WHERE edges.source = ?",
            [.text(source.uuidString)]
        ) { statement in
            var result: [EdgeView] = []
            while try database.next(statement) {
                result.append(
                    EdgeView(
                        target: NodeView(
                            id: try database.uuid(statement, column: 0),
                            node: try self.decoder.decode(
                                Node.self,
                                from: database.data(statement, column: 1)
                            )
                        ),
                        cost: try self.decoder.decode(Cost.self, from: database.data(statement, column: 2))
                    )
                )
            }
            return result
        }
    }

    /// Test UUID membership using the unique ID index.
    func contains(_ id: UUID, database: SQLiteConnection) throws -> Bool {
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

/// Additional graph operations backed by the store's indexed node and edge tables.
extension SQLiteStore {
    /// Read a source node and its complete adjacency list.
    public func edges(node: UUID) throws -> EdgePage {
        let database = try self.database
        return EdgePage(
            node: try self.readNode(node, database: database),
            edges: try self.readEdges(node, database: database)
        )
    }

    /// Read adjacency lists in requested source order.
    public func edges(nodes: [UUID]) throws -> [EdgePage] {
        let database = try self.database
        return try nodes.map {
            EdgePage(
                node: try self.readNode($0, database: database),
                edges: try self.readEdges($0, database: database)
            )
        }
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

    /// Retrieve a node by its UUID.
    public func node(id: UUID) throws -> NodeView {
        try self.readNode(id, database: self.database)
    }

    /// Retrieve nodes in requested UUID order, rejecting missing IDs.
    public func nodes(ids: [UUID]) throws -> [NodeView] {
        let database = try self.database
        return try ids.map { try self.readNode($0, database: database) }
    }

    /// Read one stored node, rejecting a missing ID.
    func readNode(_ id: UUID, database: SQLiteConnection) throws -> NodeView {
        try database.statement("SELECT payload FROM nodes WHERE id = ?", [.text(id.uuidString)]) {
            guard try database.next($0) else {
                throw StorageError.invalidInput(message: "Node does not exist in storage.")
            }
            return NodeView(
                id: id,
                node: try self.decoder.decode(Node.self, from: database.data($0, column: 0))
            )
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
}

// swiftlint:enable file_length
