import Foundation
import StringHelpers
import VHDLKripkeStructures

/// Add graphviz representations.
extension KripkeStructureStore {

    /// A Graphviz representation of the Kripke structure stored in this store.
    /// - Throws: An error if the operation fails.
    /// - Warning: This property stores the entire store in memory before converting the graphviz string. If
    /// you would like a less memory-intensive solution, use the ``writeGraphviz(to:)`` method.
    @inlinable public var graphviz: String {
        get async throws {
            (try await KripkeStructure(store: self)).graphviz
        }
    }

    // swiftlint:disable cyclomatic_complexity function_body_length

    /// Iteratively write a graphviz representation of this store into the given file path.
    /// - Parameter url: The location of the graphviz file.
    /// - Throws: An error if the operation fails.
    @inlinable
    public func writeGraphviz(to url: URL) async throws {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        if !manager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard manager.createFile(atPath: url.path, contents: nil) else {
                throw StorageError.invalidInput(
                    message: "Failed to create file at path:\n\(url.path)"
                )
            }
        } else if isDirectory.boolValue {
            throw StorageError.invalidInput(
                message: "Expected a file to write graphivz content but got a directory:\n\(url.path)"
            )
        } else {
            try manager.removeItem(at: url)
            guard manager.createFile(atPath: url.path, contents: nil) else {
                throw StorageError.invalidInput(
                    message: "Failed to create file at path:\n\(url.path)"
                )
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let header = Data("digraph {\n".utf8)
        handle.write(header)
        var initialCursor: StoreCursor?
        var initialIDs: Set<UUID> = []
        repeat {
            let page = try await self.initialNodes(after: initialCursor, limit: 1024)
            initialIDs.formUnion(page.items.map(\.id))
            initialCursor = page.nextCursor
        } while initialCursor != nil
        var edgesCursor: StoreCursor?
        repeat {
            let page = try await self.edges(after: edgesCursor, limit: 1024)
            var lines: [String] = []
            lines.reserveCapacity(page.items.reduce(0) { $0 + $1.edges.count + 1 })
            for view in page.items {
                let id = view.node.id
                let nodeStr = "\"\(id)\" [style=rounded shape=record label=\"\(view.node.node.graphviz)\"]"
                if initialIDs.contains(id) {
                    lines.append("\"\(id)-0\" [shape=point]\n\(nodeStr)\n\"\(id)-0\" -> \"\(id)\"")
                } else {
                    lines.append(nodeStr)
                }
                for edge in view.edges {
                    lines.append("\"\(id)\" -> \"\(edge.target.id)\" [label=\(edge.cost.graphviz)]")
                }
            }
            handle.write(Data((lines.joined(separator: "\n").indent(amount: 1) + "\n").utf8))
            edgesCursor = page.nextCursor
        } while edgesCursor != nil
        handle.write(Data("}\n".utf8))
    }

    // swiftlint:enable cyclomatic_complexity function_body_length
}
