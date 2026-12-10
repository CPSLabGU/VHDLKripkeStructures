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
    private static let edgeBatchSize = 1024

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

            while let line = try reader.nextLine() {
                let recordType = try decoder.decode(JSONLinesRecordType.self, from: line).type
                switch recordType {
                case "node":
                    guard phase == 0 else {
                        throw StorageError.corruptedStore(message: "Node records must precede other records.")
                    }
                    let record = try decoder.decode(KripkeStructureNodeRecord.self, from: line)
                    guard record.type == recordType else {
                        throw StorageError.corruptedStore(message: "Invalid node record type.")
                    }
                    try await store.addNode(node: record.node, withID: record.id)
                    nodeCount += 1
                case "initial":
                    guard phase <= 1 else {
                        throw StorageError.corruptedStore(
                            message: "Initial records must precede edge records."
                        )
                    }
                    phase = 1
                    let record = try decoder.decode(KripkeStructureInitialRecord.self, from: line)
                    guard record.type == recordType else {
                        throw StorageError.corruptedStore(message: "Invalid initial-node record.")
                    }
                    guard !(try await store.isInitial(node: record.nodeID)) else {
                        throw StorageError.corruptedStore(message: "Duplicate initial-node record.")
                    }
                    try await store.makeInitial(node: record.nodeID)
                    initialNodeCount += 1
                case "edge":
                    phase = 2
                    let record = try decoder.decode(KripkeStructureEdgeRecord.self, from: line)
                    guard record.type == recordType else {
                        throw StorageError.corruptedStore(message: "Invalid edge record type.")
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
                    edgeCount += 1
                    if pendingEdges.count >= Self.edgeBatchSize {
                        try await Self.flushEdges(
                            pendingEdges,
                            sourceID: pendingSourceFileID,
                            into: store
                        )
                        pendingEdges.removeAll(keepingCapacity: true)
                    }
                case "end":
                    try await Self.flushEdges(
                        pendingEdges,
                        sourceID: pendingSourceFileID,
                        into: store
                    )
                    let footer = try decoder.decode(KripkeStructureFooter.self, from: line)
                    guard footer.type == recordType, footer.nodeCount == nodeCount,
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
                default:
                    throw StorageError.corruptedStore(
                        message: "Unknown JSON Lines record type: \(recordType)."
                    )
                }
            }
            throw StorageError.corruptedStore(message: "JSON Lines file is missing its footer.")
        } catch {
            try? await store.reset()
            throw error
        }
    }
    // swiftlint:enable function_body_length cyclomatic_complexity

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
                Edge(target: target, cost: pending.cost)
            }
        _ = try await store.addEdges(node: sourceID, edges: edges)
    }
}

/// The discriminator used to select a JSON Lines record type.
private struct JSONLinesRecordType: Decodable {
    /// The record's type tag.
    let type: String
}
