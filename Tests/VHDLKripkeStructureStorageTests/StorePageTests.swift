import Foundation
import Testing
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLParsing

/// Tests for store pages.
@Suite
struct StorePageTests {

    /// Verify pages preserve values and optional cursors for different item types.
    @Test("Store pages retain items and an optional continuation cursor.")
    func testStorePageInitialisation() throws {
        let cursor = StoreCursor(token: Data([1, 2, 3]))
        let page = StorePage(items: [1, 2, 3], nextCursor: cursor)
        #expect(page.items == [1, 2, 3])
        #expect(page.nextCursor == cursor)

        let empty = StorePage<Int>(items: [], nextCursor: nil)
        #expect(empty.items.isEmpty)
        #expect(empty.nextCursor == nil)

        let state = try #require(VariableName(rawValue: "State"))
        let property = try #require(VariableName(rawValue: "Value"))
        let source = Node(
            type: .read,
            currentState: state,
            executeOnEntry: true,
            nextState: state,
            properties: [property: .integer(value: 0)]
        )
        let view = EdgePage(node: NodeView(id: UUID(), node: source), edges: [])
        let edgePage = StorePage(items: [view], nextCursor: nil)
        #expect(edgePage.items == [view])
        #expect(edgePage.nextCursor == nil)
    }
}
