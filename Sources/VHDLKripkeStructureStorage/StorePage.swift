/// A bounded batch of values returned from a store.
public struct StorePage<Element: Sendable>: Sendable {

    /// The values in this batch.
    public let items: [Element]

    /// The cursor to use to request the next batch, or `nil` when this is the last batch.
    public let nextCursor: StoreCursor?

    /// Create a page of values and its optional continuation cursor.
    @inlinable
    public init(items: [Element], nextCursor: StoreCursor?) {
        self.items = items
        self.nextCursor = nextCursor
    }

}
