import Foundation

/// An opaque continuation token returned by a store read.
///
/// The token is specific to the store and query that produced it. Its representation is owned by the store
/// implementation and must not be interpreted by callers.
public struct StoreCursor: Sendable, Equatable, Hashable, Codable {

    /// The backend-owned cursor representation.
    public let token: Data

    /// Create a cursor from its backend-owned representation.
    @inlinable
    public init(token: Data) {
        self.token = token
    }

}
