import Foundation
import VHDLKripkeStructures

/// A pending transition stored as exported target ID and cost.
private struct PendingJSONLineEdge {
    /// The target node's ID in the source file.
    let targetID: UUID

    /// The transition cost.
    let cost: Cost
}

/// Reads newline-delimited records in bounded chunks.
private struct JSONLinesReader {
    /// The open file handle.
    private let handle: FileHandle

    /// Bytes read that have not yet formed a full line.
    private var buffer = Data()

    /// Whether the underlying handle reached end-of-file.
    private var reachedEnd = false

    /// Create a reader for an open file.
    init(handle: FileHandle) {
        self.handle = handle
    }

    /// Return the next non-empty line, or `nil` at end-of-file.
    mutating func nextLine() throws -> Data? {
        while true {
            if let newline = self.buffer.firstIndex(of: 0x0A) {
                var line = Data(self.buffer[..<newline])
                self.buffer.removeSubrange(...newline)
                if line.last == 0x0D {
                    line.removeLast()
                }
                if line.isEmpty {
                    continue
                }
                return line
            }
            if self.reachedEnd {
                guard !self.buffer.isEmpty else {
                    return nil
                }
                let line = self.buffer
                self.buffer.removeAll(keepingCapacity: false)
                return line
            }
            guard let chunk = try self.handle.read(upToCount: 64 * 1024), !chunk.isEmpty else {
                self.reachedEnd = true
                continue
            }
            self.buffer.append(chunk)
        }
    }
}

/// Incrementally imports the versioned graph JSON Lines format into any store backend.
enum KripkeStructureStoreJSONLinesImporter {
    /// Maximum records buffered before an import write.
    private static let batchSize = 1024

    /// Read graph records and write them to an empty store as they are decoded.
    static func load<Store: KripkeStructureStore>(
        from fileURL: URL,
        into store: Store,
        decoder: JSONDecoder
    ) async throws {
        guard fileURL.isFileURL else {
            throw StorageError.invalidInput(message: "A file URL is required.")
        }
        let existingNodes = try await store.nodes(after: nil, limit: 1)
        guard existingNodes.items.isEmpty else {
            throw StorageError.invalidInput(message: "JSON Lines can only be loaded into an empty store.")
        }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var reader = JSONLinesReader(handle: handle)
        try await Self.decodeRecords(from: &reader, into: store, decoder: decoder)
    }

    // swiftlint:disable function_body_length cyclomatic_complexity
    /// Validate the header and process each record until its footer.
    private static func decodeRecords<Store: KripkeStructureStore>(
        from reader: inout JSONLinesReader,
        into store: Store,
        decoder: JSONDecoder
    ) async throws {
        do {
            guard let headerData = try reader.nextLine() else {
                throw StorageError.corruptedStore(message: "JSON Lines file is empty.")
            }
            let header = try decoder.decode(KripkeStructureHeader.self, from: headerData)
            guard header.type == "header", header.format == "KripkeStructureJSONLines", header.version == 1
            else {
                throw StorageError.corruptedStore(message: "Unsupported Kripke structure JSON Lines format.")
            }

            var nodeCount = 0
            var initialNodeCount = 0
            var edgeCount = 0
            var phase = 0
            var pendingSourceFileID: UUID?
            var pendingEdges: [PendingJSONLineEdge] = []
            var pendingNodes: [KripkeStructureNodeRecord] = []
            var pendingInitials: [UUID] = []
            var pendingSQLiteEdges: [KripkeStructureEdgeRecord] = []
            let sqlite = store as? SQLiteStore

            while let line = try reader.nextLine() {
                let record = try decoder.decode(JSONLinesRecord.self, from: line)
                switch record {
                case .node(let record):
                    guard phase == 0 else {
                        throw StorageError.corruptedStore(message: "Node records must precede other records.")
                    }
                    if let sqlite {
                        pendingNodes.append(record)
                        if pendingNodes.count >= Self.batchSize {
                            try await Self.flushNodes(pendingNodes, into: sqlite)
                            pendingNodes.removeAll(keepingCapacity: true)
                        }
                    } else {
                        try await store.addNode(node: record.node, withID: record.id)
                    }
                    nodeCount += 1
                case .initial(let record):
                    guard phase <= 1 else {
                        throw StorageError.corruptedStore(
                            message: "Initial records must precede edge records."
                        )
                    }
                    if let sqlite, !pendingNodes.isEmpty {
                        try await Self.flushNodes(pendingNodes, into: sqlite)
                        pendingNodes.removeAll(keepingCapacity: true)
                    }
                    phase = 1
                    if let sqlite {
                        pendingInitials.append(record.nodeID)
                        if pendingInitials.count >= Self.batchSize {
                            try await sqlite.importInitials(pendingInitials)
                            pendingInitials.removeAll(keepingCapacity: true)
                        }
                    } else {
                        guard !(try await store.isInitial(node: record.nodeID)) else {
                            throw StorageError.corruptedStore(message: "Duplicate initial-node record.")
                        }
                        try await store.makeInitial(node: record.nodeID)
                    }
                    initialNodeCount += 1
                case .edge(let record):
                    if let sqlite, !pendingNodes.isEmpty {
                        try await Self.flushNodes(pendingNodes, into: sqlite)
                        pendingNodes.removeAll(keepingCapacity: true)
                    }
                    if let sqlite, !pendingInitials.isEmpty {
                        try await sqlite.importInitials(pendingInitials)
                        pendingInitials.removeAll(keepingCapacity: true)
                    }
                    phase = 2
                    edgeCount += 1
                    if let sqlite {
                        pendingSQLiteEdges.append(record)
                        if pendingSQLiteEdges.count >= Self.batchSize {
                            try await sqlite.importEdges(pendingSQLiteEdges)
                            pendingSQLiteEdges.removeAll(keepingCapacity: true)
                        }
                        continue
                    }
                    if let pendingSourceFileID, pendingSourceFileID != record.sourceID {
                        try await Self.flushEdges(
                            pendingEdges,
                            sourceID: pendingSourceFileID,
                            into: store
                        )
                        pendingEdges.removeAll(keepingCapacity: true)
                    }
                    pendingSourceFileID = record.sourceID
                    pendingEdges.append(PendingJSONLineEdge(targetID: record.targetID, cost: record.cost))
                    if pendingEdges.count >= Self.batchSize {
                        try await Self.flushEdges(
                            pendingEdges,
                            sourceID: pendingSourceFileID,
                            into: store
                        )
                        pendingEdges.removeAll(keepingCapacity: true)
                    }
                case .end(let footer):
                    if let sqlite, !pendingNodes.isEmpty {
                        try await Self.flushNodes(pendingNodes, into: sqlite)
                        pendingNodes.removeAll(keepingCapacity: true)
                    }
                    if let sqlite {
                        try await sqlite.importInitials(pendingInitials)
                        try await sqlite.importEdges(pendingSQLiteEdges)
                    }
                    try await Self.flushEdges(
                        pendingEdges,
                        sourceID: pendingSourceFileID,
                        into: store
                    )
                    guard footer.nodeCount == nodeCount,
                        footer.initialNodeCount == initialNodeCount,
                        footer.edgeCount == edgeCount
                    else {
                        throw StorageError.corruptedStore(
                            message: "JSON Lines footer counts do not match records."
                        )
                    }
                    guard try reader.nextLine() == nil else {
                        throw StorageError.corruptedStore(
                            message: "Records found after the JSON Lines footer."
                        )
                    }
                    return
                }
            }
            throw StorageError.corruptedStore(message: "JSON Lines file is missing its footer.")
        } catch {
            try? await store.reset()
            throw error
        }
    }
    // swiftlint:enable function_body_length cyclomatic_complexity

    /// Prepare and insert a node batch.
    private static func flushNodes(_ records: [KripkeStructureNodeRecord], into sqlite: SQLiteStore)
        async throws
    {
        guard !records.isEmpty else { return }
        let workers = min(max(1, ProcessInfo.processInfo.activeProcessorCount), max(1, records.count / 64))
        guard workers > 1 else {
            try await sqlite.importNodes(Self.prepareNodes(records[...]))
            return
        }
        let size = (records.count + workers - 1) / workers
        let prepared = try await withThrowingTaskGroup(of: (Int, [SQLiteImportedNode]).self) { group in
            for start in stride(from: 0, to: records.count, by: size) {
                let chunk = records[start..<min(start + size, records.count)]
                group.addTask { (start, try Self.prepareNodes(chunk)) }
            }
            var chunks: [(Int, [SQLiteImportedNode])] = []
            for try await chunk in group { chunks.append(chunk) }
            return chunks.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
        try await sqlite.importNodes(prepared)
    }

    /// Encode node payloads for a concurrent insertion batch.
    private static func prepareNodes(_ records: ArraySlice<KripkeStructureNodeRecord>) throws
        -> [SQLiteImportedNode]
    {
        let encoder = SQLiteStore.makeEncoder()
        return try records.map { record in
            try SQLiteImportedNode(
                id: record.id,
                prepared: SQLitePreparedNode(node: record.node, encoder: encoder)
            )
        }
    }

    /// Resolve target nodes and write one complete outgoing edge list.
    private static func flushEdges<Store: KripkeStructureStore>(
        _ pendingEdges: [PendingJSONLineEdge],
        sourceID: UUID?,
        into store: Store
    ) async throws {
        guard !pendingEdges.isEmpty else {
            return
        }
        guard let sourceID else {
            throw StorageError.corruptedStore(message: "Edge list has no source node ID.")
        }
        let targetNodes = try await store.nodes(ids: pendingEdges.map(\.targetID))
        guard targetNodes.count == pendingEdges.count else {
            throw StorageError.corruptedStore(message: "Edge target count does not match edge records.")
        }
        let edges = zip(pendingEdges, targetNodes)
            .map { pending, target in
                Edge(target: target.node, cost: pending.cost)
            }
        _ = try await store.addEdges(node: sourceID, edges: edges)
    }
}

/// A decoded JSON Lines graph record.
private enum JSONLinesRecord: Decodable {
    /// A graph node record.
    case node(KripkeStructureNodeRecord)
    /// An initial-node record.
    case initial(KripkeStructureInitialRecord)
    /// A directed edge record.
    case edge(KripkeStructureEdgeRecord)
    /// The final count record.
    case end(KripkeStructureFooter)

    /// Coding keys shared by all record variants.
    private enum CodingKeys: String, CodingKey {
        /// Identifies the record variant.
        case type
    }

    /// Decode the enum case selected by the record's `type` field.
    @inlinable
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "node":
            self = .node(try KripkeStructureNodeRecord(from: decoder))
        case "initial":
            self = .initial(try KripkeStructureInitialRecord(from: decoder))
        case "edge":
            self = .edge(try KripkeStructureEdgeRecord(from: decoder))
        case "end":
            self = .end(try KripkeStructureFooter(from: decoder))
        default:
            throw StorageError.corruptedStore(message: "Unknown JSON Lines record type: \(type).")
        }
    }
}
