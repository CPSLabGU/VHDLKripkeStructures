import Foundation
import Testing
import VHDLKripkeStructureStorage

/// Tests for store cursors.
@Suite
struct StoreCursorTests {

    /// Verify cursor value semantics and token preservation.
    @Test("Cursors retain token bytes and use them for equality and hashing.")
    func testCursorEqualityAndHashing() {
        var bytes = Data([0, 1, 128, 255])
        let cursor = StoreCursor(token: bytes)
        let equal = StoreCursor(token: Data([0, 1, 128, 255]))
        bytes[0] = 9

        #expect(cursor.token == Data([0, 1, 128, 255]))
        #expect(cursor == equal)
        #expect(Set([cursor, equal]).count == 1)
        #expect(cursor != StoreCursor(token: bytes))
        #expect(cursor != StoreCursor(token: Data()))
    }

    /// Verify cursors encode and decode empty and arbitrary binary tokens.
    @Test("Empty and binary cursors survive Codable round trips.")
    func testCursorCodable() throws {
        let cursors = [StoreCursor(token: Data()), StoreCursor(token: Data([0, 1, 128, 255]))]
        for cursor in cursors {
            let data = try JSONEncoder().encode(cursor)
            #expect(try JSONDecoder().decode(StoreCursor.self, from: data) == cursor)
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(StoreCursor.self, from: Data("{}".utf8))
        }
    }
}
