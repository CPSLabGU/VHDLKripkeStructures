import Foundation
import VHDLKripkeStructures

/// JSON Lines record describing the exported graph format.
struct KripkeStructureHeader: Codable {
    let type: String
    let format: String
    let version: Int
}

/// JSON Lines record containing one graph node.
struct KripkeStructureNodeRecord: Codable, Sendable {
    let type: String
    let id: UUID
    let node: Node
}

/// JSON Lines record marking an initial node.
struct KripkeStructureInitialRecord: Codable, Sendable {
    let type: String
    let nodeID: UUID
}

/// JSON Lines record containing one directed, costed transition.
struct KripkeStructureEdgeRecord: Codable, Sendable {
    let type: String
    let sourceID: UUID
    let targetID: UUID
    let cost: Cost
}

/// JSON Lines record terminating the export and recording its counts.
struct KripkeStructureFooter: Codable {
    let type: String
    let nodeCount: Int
    let initialNodeCount: Int
    let edgeCount: Int
}

/// Add incremental JSON Lines export to graph stores.
extension KripkeStructureStore {

    /// Write the stored graph as a versioned JSON Lines file without materializing the full graph.
    ///
    /// The output consists of one JSON object per line: a header, node records, initial-node records,
    /// edge records, and a final count record. Node and edge ordering is unspecified. The `limit` used for
    /// edge pages counts source edge lists, so a single high-degree node may require memory proportional to
    /// its outgoing edge count. The caller must prevent store mutation for the duration of this operation.
    /// The destination is atomically replaced only after the export completes successfully.
    ///
    /// - Parameters:
    ///   - fileURL: Destination file URL. Its parent directory must already exist.
    ///   - encoder: Encoder used for each individual record. Pretty-printed output is disabled to keep records
    ///     on single lines.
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

        func writePages<Record: Codable & Sendable, Cursor: Sendable>(
            _ fetch: (Cursor?) async throws -> (items: [Record], next: Cursor?)
        ) async throws -> Int {
            var cursor: Cursor?
            var count = 0
            repeat {
                try Task.checkCancellation()
                let page = try await fetch(cursor)
                for record in page.items { try writeLine(record) }
                count += page.items.count
                cursor = page.next
            } while cursor != nil
            return count
        }

        try writeLine(
            KripkeStructureHeader(type: "header", format: "KripkeStructureJSONLines", version: 1)
        )

        if let sqlite = self as? SQLiteStore {
            nodeCount = try await writePages { try await sqlite.exportNodes(after: $0, limit: pageSize) }
            initialNodeCount = try await writePages {
                try await sqlite.exportInitials(after: $0, limit: pageSize)
            }
            edgeCount = try await writePages { try await sqlite.exportEdges(after: $0, limit: pageSize) }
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

}
