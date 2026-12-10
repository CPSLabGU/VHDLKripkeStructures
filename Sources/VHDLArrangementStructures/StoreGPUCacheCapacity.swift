/// Capacity planning for packed GPU output, without requiring Metal in tests.
struct StoreGPUCacheCapacity: Equatable {
    /// Allocated source-count slots.
    var sources = 0
    /// Allocated packed-target slots.
    var targets = 0

    /// Choose a capacity without overflowing when approaching the device's buffer limit.
    private static func grow(_ current: Int, required: Int, limit: Int) -> Int {
        guard required > current || current == 0 else { return current }
        return min(limit, max(required, current > limit / 2 ? limit : max(1, current * 2)))
    }

    /// Grow geometrically within the available memory and individual Metal buffer limits.
    func growing(
        sources: Int,
        targets: Int,
        availableBytes: Int,
        maxBufferLength: Int
    ) -> Self? {
        guard sources >= 0, targets >= 0, availableBytes >= 0 else { return nil }
        let limit = maxBufferLength / MemoryLayout<UInt32>.stride
        guard sources <= limit, targets <= limit else { return nil }
        let newSources = Self.grow(self.sources, required: sources, limit: limit)
        let newTargets = Self.grow(self.targets, required: targets, limit: limit)
        let sourceBytes = newSources == self.sources ? 0 : newSources * MemoryLayout<UInt32>.stride
        let targetBytes = newTargets == self.targets ? 0 : newTargets * MemoryLayout<UInt32>.stride
        guard sourceBytes <= availableBytes, targetBytes <= availableBytes - sourceBytes else { return nil }
        return Self(sources: newSources, targets: newTargets)
    }

}
