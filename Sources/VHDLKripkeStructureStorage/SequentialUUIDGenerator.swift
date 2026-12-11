import Foundation

/// Generates UUIDv7-style identifiers that increase monotonically within one generator.
struct SequentialUUIDGenerator {
    /// Milliseconds since the Unix epoch when the generator was created.
    private let timestamp: UInt64
    /// A randomly seeded counter, leaving ample room before overflow.
    private var counter: UInt64

    /// Create a generator seeded with the current time and a random counter.
    init(timestamp: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000), counter: UInt64? = nil) {
        self.timestamp = timestamp & 0xFFFF_FFFF_FFFF
        self.counter = counter ?? (UInt64.random(in: 0...UInt64.max) >> 12)
    }

    /// Return the next identifier; its byte and string orderings both increase.
    mutating func next() -> UUID {
        self.counter &+= 1
        let high = (self.timestamp << 16) | 0x7000 | ((self.counter >> 52) & 0x0FFF)
        let low =
            0x8000_0000_0000_0000 | ((self.counter & 0x000F_FFFF_FFFF_FFFF) << 10)
            | (UInt64.random(in: 0...0x3FF))
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: high >> UInt64(shift)))
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: low >> UInt64(shift)))
        }
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
            )
        )
    }
}
