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
        var nodesCursor: StoreCursor?
        var baseIndex = 0
        repeat {
            let page = try await self.nodes(after: nodesCursor, limit: 1024)
            var nodes: [String] = []
            nodes.reserveCapacity(page.items.count)
            let ids = try await self.ids(nodes: page.items.map(\.node))
            for (index, view) in page.items.enumerated() {
                let value = index + baseIndex
                let node = view.node.graphviz
                let nodeStr = "\"\(value)\" [style=rounded shape=record label=\"\(node)\"]"
                guard let id = ids[index] else {
                    throw StorageError.corruptedStore(
                        message: "Failed to retrieve ID for node at index \(index)"
                    )
                }
                guard try await self.isInitial(node: id) else {
                    nodes.append(nodeStr)
                    continue
                }
                nodes.append("\"\(value)-0\" [shape=point]\n\(nodeStr)\n\"\(value)-0\" -> \"\(value)\"")
            }
            handle.write(Data(nodes.joined(separator: "\n").indent(amount: 1).utf8))
            baseIndex += page.items.count
            nodesCursor = page.nextCursor
        } while nodesCursor != nil
        var edgesCursor: StoreCursor?
        repeat {
            let page = try await self.edges(after: edgesCursor, limit: 128)
            var edgeStrs: [String] = []
            edgeStrs.reserveCapacity(page.items.reduce(0) { $0 + $1.edges.count })
            for view in page.items {
                for edge in view.edges {
                    guard let target = try await self.id(node: edge.target) else {
                        throw StorageError.corruptedStore(message: "Missing node in store.")
                    }
                    edgeStrs.append("\"\(view.nodeId)\" -> \"\(target)\" [label=\(edge.cost.graphviz)]")
                }
            }
            handle.write(Data(edgeStrs.joined(separator: "\n").indent(amount: 1).utf8))
            edgesCursor = page.nextCursor
        } while edgesCursor != nil
        handle.write(Data("\n}\n".utf8))
    }

    // swiftlint:enable cyclomatic_complexity function_body_length
}
