import Foundation
import VHDLKripkeStructures

/// JSON Lines record describing the exported graph format.
@usableFromInline
struct KripkeStructureHeader: Codable {
    /// The record discriminator.
    @usableFromInline let type: String
    /// The format name.
    @usableFromInline let format: String
    /// The format version.
    @usableFromInline let version: Int

    /// Create a header record for the JSON Lines export.
    @inlinable
    init(type: String, format: String, version: Int) {
        self.type = type
        self.format = format
        self.version = version
    }
}

/// JSON Lines record containing one graph node.
@usableFromInline
struct KripkeStructureNodeRecord: Codable, Sendable {
    /// The record discriminator.
    @usableFromInline let type: String
    /// The node's stable identifier.
    @usableFromInline let id: UUID
    /// The node value.
    @usableFromInline let node: Node

    /// Create a node record for the JSON Lines export.
    @inlinable
    init(type: String, id: UUID, node: Node) {
        self.type = type
        self.id = id
        self.node = node
    }
}

/// JSON Lines record marking an initial node.
@usableFromInline
struct KripkeStructureInitialRecord: Codable, Sendable {
    /// The record discriminator.
    @usableFromInline let type: String
    /// The initial node's identifier.
    @usableFromInline let nodeID: UUID

    /// Create an initial-node record for the JSON Lines export.
    @inlinable
    init(type: String, nodeID: UUID) {
        self.type = type
        self.nodeID = nodeID
    }
}

/// JSON Lines record containing one directed, costed transition.
@usableFromInline
struct KripkeStructureEdgeRecord: Codable, Sendable {
    /// The record discriminator.
    @usableFromInline let type: String
    /// The source node's identifier.
    @usableFromInline let sourceID: UUID
    /// The target node's identifier.
    @usableFromInline let targetID: UUID
    /// The transition cost.
    @usableFromInline let cost: Cost

    /// Create an edge record for the JSON Lines export.
    @inlinable
    init(type: String, sourceID: UUID, targetID: UUID, cost: Cost) {
        self.type = type
        self.sourceID = sourceID
        self.targetID = targetID
        self.cost = cost
    }
}

/// JSON Lines record terminating the export and recording its counts.
@usableFromInline
struct KripkeStructureFooter: Codable {
    /// The record discriminator.
    @usableFromInline let type: String
    /// The exported node count.
    @usableFromInline let nodeCount: Int
    /// The exported initial-node count.
    @usableFromInline let initialNodeCount: Int
    /// The exported edge count.
    @usableFromInline let edgeCount: Int

    /// Create a footer record for the JSON Lines export.
    @inlinable
    init(type: String, nodeCount: Int, initialNodeCount: Int, edgeCount: Int) {
        self.type = type
        self.nodeCount = nodeCount
        self.initialNodeCount = initialNodeCount
        self.edgeCount = edgeCount
    }
}

/// Add incremental JSON Lines export to graph stores.
extension KripkeStructureStore {

    // Keep the storage traversal and atomic-file lifecycle together as one operation.
    // swiftlint:disable function_body_length cyclomatic_complexity
    /// Write the stored graph as a versioned JSON Lines file without materializing the full graph.
    ///
    /// The output consists of one JSON object per line: a header, node records, initial-node records,
    /// edge records, and a final count record. Node and edge ordering is unspecified.
    /// Edge-page limits count source edge lists, so a single high-degree node may require memory
    /// proportional to its outgoing edge count. The caller must prevent store mutation for the duration
    /// of this operation.
    /// The destination is atomically replaced only after the export completes successfully.
    ///
    /// - Parameters:
    ///   - fileURL: Destination file URL. Its parent directory must already exist.
    ///   - encoder: Encoder used for each individual record. Pretty-printed output is disabled to keep
    ///     records on single lines.
    ///   - pageSize: Maximum records fetched per SQLite page, or nodes or source lists for other stores.
    /// - Throws: An error if the store cannot be read, a referenced node is missing, or writing fails.
    public func writeJSONLines(
        to fileURL: URL,
        encoder: JSONEncoder = JSONEncoder(),
        pageSize: Int = 1024
    ) async throws {
        guard fileURL.isFileURL, pageSize > 0 else {
            throw StorageError.invalidInput(message: "A file URL and positive page size are required.")
        }
        let fileManager = FileManager.default
        let temporaryURL =
            fileURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        guard fileManager.createFile(atPath: temporaryURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: temporaryURL])
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: temporaryURL)
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
        defer {
            try? handle.close()
            try? fileManager.removeItem(at: temporaryURL)
        }
        let lineEncoder = JSONEncoder()
        lineEncoder.dateEncodingStrategy = encoder.dateEncodingStrategy
        lineEncoder.dataEncodingStrategy = encoder.dataEncodingStrategy
        lineEncoder.nonConformingFloatEncodingStrategy = encoder.nonConformingFloatEncodingStrategy
        lineEncoder.keyEncodingStrategy = encoder.keyEncodingStrategy
        lineEncoder.userInfo = encoder.userInfo
        lineEncoder.outputFormatting = encoder.outputFormatting.subtracting(.prettyPrinted)
        var nodeCount = 0
        var initialNodeCount = 0
        var edgeCount = 0
        var buffer = Data()
        let bufferSize = 256 * 1024

        func flush() throws {
            guard !buffer.isEmpty else { return }
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
        }

        func writeLine<Record: Encodable>(_ record: Record) throws {
            let data = try lineEncoder.encode(record)
            if data.count >= bufferSize - buffer.count { try flush() }
            buffer.append(data)
            buffer.append(0x0A)
            if buffer.count >= bufferSize { try flush() }
        }

        func writePages<Row: Sendable, Cursor: Sendable>(
            _ fetch: (Cursor?) async throws -> (items: [Row], next: Cursor?),
            _ write: (Row) throws -> Void
        ) async throws -> Int {
            var cursor: Cursor?
            var count = 0
            repeat {
                try Task.checkCancellation()
                let page = try await fetch(cursor)
                for row in page.items { try write(row) }
                count += page.items.count
                cursor = page.next
            } while cursor != nil
            return count
        }

        try writeLine(
            KripkeStructureHeader(type: "header", format: "KripkeStructureJSONLines", version: 1)
        )

        if let sqlite = self as? SQLiteStore {
            let decoder = SQLiteStore.makeDecoder()
            // Stored payloads only differ from re-encoded records in key spelling.
            var raw = false
            if case .useDefaultKeys = lineEncoder.keyEncodingStrategy { raw = true }

            func writeRaw(_ parts: [Data]) throws {
                let count = parts.reduce(1) { $0 + $1.count }
                if count >= bufferSize - buffer.count { try flush() }
                for part in parts { buffer.append(part) }
                buffer.append(0x0A)
                if buffer.count >= bufferSize { try flush() }
            }

            func quoted(_ text: String) -> Data { Data("\"\(text)\"".utf8) }

            nodeCount = try await writePages {
                try await sqlite.exportNodes(after: $0, limit: pageSize)
            } _: { (row: SQLiteExportNode) in
                if raw {
                    try writeRaw([
                        Data("{\"type\":\"node\",\"id\":".utf8), quoted(row.id), Data(",\"node\":".utf8),
                        row.payload, Data("}".utf8),
                    ])
                } else {
                    guard let id = UUID(uuidString: row.id) else {
                        throw StorageError.corruptedStore(message: "Invalid stored UUID.")
                    }
                    let node = try decoder.decode(Node.self, from: row.payload)
                    try writeLine(KripkeStructureNodeRecord(type: "node", id: id, node: node))
                }
            }
            initialNodeCount = try await writePages {
                try await sqlite.exportInitials(after: $0, limit: pageSize)
            } _: { (id: String) in
                if raw {
                    try writeRaw([Data("{\"type\":\"initial\",\"nodeID\":".utf8), quoted(id), Data("}".utf8)])
                } else {
                    guard let uuid = UUID(uuidString: id) else {
                        throw StorageError.corruptedStore(message: "Invalid stored UUID.")
                    }
                    try writeLine(KripkeStructureInitialRecord(type: "initial", nodeID: uuid))
                }
            }
            edgeCount = try await writePages {
                try await sqlite.exportEdges(after: $0, limit: pageSize)
            } _: { (row: SQLiteExportEdge) in
                if raw {
                    try writeRaw([
                        Data("{\"type\":\"edge\",\"sourceID\":".utf8), quoted(row.source),
                        Data(",\"targetID\":".utf8), quoted(row.target), Data(",\"cost\":".utf8), row.cost,
                        Data("}".utf8),
                    ])
                } else {
                    guard let source = UUID(uuidString: row.source), let target = UUID(uuidString: row.target)
                    else {
                        throw StorageError.corruptedStore(message: "Invalid stored UUID.")
                    }
                    let cost = try decoder.decode(Cost.self, from: row.cost)
                    try writeLine(
                        KripkeStructureEdgeRecord(
                            type: "edge",
                            sourceID: source,
                            targetID: target,
                            cost: cost
                        )
                    )
                }
            }
        } else {
            var nodesCursor: StoreCursor?
            repeat {
                let page = try await self.nodes(after: nodesCursor, limit: pageSize)
                let ids = try await self.ids(nodes: page.items)
                guard ids.count == page.items.count else {
                    throw StorageError.corruptedStore(message: "Node ID count does not match node count.")
                }
                for (node, id) in zip(page.items, ids) {
                    guard let id else {
                        throw StorageError.corruptedStore(message: "A stored node has no ID.")
                    }
                    try writeLine(KripkeStructureNodeRecord(type: "node", id: id, node: node))
                    nodeCount += 1
                }
                nodesCursor = page.nextCursor
            } while nodesCursor != nil

            var initialCursor: StoreCursor?
            repeat {
                let page = try await self.initialNodes(after: initialCursor, limit: pageSize)
                let ids = try await self.ids(nodes: page.items)
                guard ids.count == page.items.count else {
                    throw StorageError.corruptedStore(
                        message: "Initial node ID count does not match node count."
                    )
                }
                for id in ids {
                    guard let id else {
                        throw StorageError.corruptedStore(message: "An initial node has no stored ID.")
                    }
                    try writeLine(KripkeStructureInitialRecord(type: "initial", nodeID: id))
                    initialNodeCount += 1
                }
                initialCursor = page.nextCursor
            } while initialCursor != nil

            var edgesCursor: StoreCursor?
            repeat {
                let page = try await self.edges(after: edgesCursor, limit: pageSize)
                for view in page.items {
                    let targetNodes = view.edges.map(\.target)
                    let targetIDs = try await self.ids(nodes: targetNodes)
                    guard targetIDs.count == view.edges.count else {
                        throw StorageError.corruptedStore(
                            message: "Edge target ID count does not match edge count."
                        )
                    }
                    for (edge, targetID) in zip(view.edges, targetIDs) {
                        guard let targetID else {
                            throw StorageError.corruptedStore(message: "An edge target has no stored ID.")
                        }
                        try writeLine(
                            KripkeStructureEdgeRecord(
                                type: "edge",
                                sourceID: view.nodeId,
                                targetID: targetID,
                                cost: edge.cost
                            )
                        )
                        edgeCount += 1
                    }
                }
                edgesCursor = page.nextCursor
            } while edgesCursor != nil
        }

        try writeLine(
            KripkeStructureFooter(
                type: "end",
                nodeCount: nodeCount,
                initialNodeCount: initialNodeCount,
                edgeCount: edgeCount
            )
        )
        try flush()
        try handle.synchronize()
        try handle.close()

        if fileManager.fileExists(atPath: fileURL.path) {
            _ = try fileManager.replaceItemAt(fileURL, withItemAt: temporaryURL)
        } else {
            try fileManager.moveItem(at: temporaryURL, to: fileURL)
        }
    }
    // swiftlint:enable function_body_length cyclomatic_complexity

}
