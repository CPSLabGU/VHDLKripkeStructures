/// Mutable hash-table state used by CPU deduplication.
@usableFromInline
struct FrontierVisitedTable {
    /// The visited node id for each hash slot.
    @usableFromInline let ids: UnsafeMutablePointer<UInt32>
    /// The packed key for each hash slot.
    @usableFromInline let keys: UnsafeMutablePointer<UInt64>
    /// The mask used to wrap hash probes.
    @usableFromInline let mask: UInt32
    /// Packed keys indexed by their assigned node id.
    @usableFromInline let nodeKeys: UnsafeMutablePointer<UInt64>
    /// The next node id to assign.
    @usableFromInline var nodeCount: UInt32

    /// Initialize a new visited table with the given capacity.
    @inlinable
    init(
        ids: UnsafeMutablePointer<UInt32>,
        keys: UnsafeMutablePointer<UInt64>,
        mask: UInt32,
        nodeKeys: UnsafeMutablePointer<UInt64>,
        nodeCount: UInt32
    ) {
        self.ids = ids
        self.keys = keys
        self.mask = mask
        self.nodeKeys = nodeKeys
        self.nodeCount = nodeCount
    }

}

/// CPU equivalents of the frontier kernels, operating on the same packed tables as the GPU.
///
/// The CPU and GPU share one visited table, so ``hash(_:)`` and the probing order must match
/// the Metal source.
@usableFromInline
struct FrontierKernels {
    /// Error flag for a component node with no outgoing edges.
    @usableFromInline static let emptyEdges: UInt32 = 1

    /// Error flag for a combined node with no valid successor.
    @usableFromInline static let noSuccessors: UInt32 = 2

    /// Error flag for conflicting values of an external variable.
    @usableFromInline static let conflictingGlobals: UInt32 = 4

    /// An unoccupied visited-table slot.
    @usableFromInline static let empty = UInt32.max

    /// The number of instances packed into each key.
    @usableFromInline let instanceCount: Int

    /// The number of global variables constraining transitions.
    @usableFromInline let globalCount: Int

    /// The scratch stride reserved for each instance's successors.
    @usableFromInline let maxEdges: Int

    /// The bit position of each instance's local node index.
    @usableFromInline let shifts: UnsafePointer<UInt32>

    /// The bit mask of each instance's local node index.
    @usableFromInline let masks: UnsafePointer<UInt64>

    /// The first table row of each instance's nodes.
    @usableFromInline let nodeBase: UnsafePointer<UInt32>

    /// The first transition of each node.
    @usableFromInline let edgeStarts: UnsafePointer<UInt32>

    /// The transition count of each node.
    @usableFromInline let edgeCounts: UnsafePointer<UInt32>

    /// The local target index of each transition.
    @usableFromInline let edgeTargets: UnsafePointer<UInt32>

    /// Whether each transition satisfies its static constraints.
    @usableFromInline let edgeStatic: UnsafePointer<UInt8>

    /// The first global constraint of each transition.
    @usableFromInline let constraintStarts: UnsafePointer<UInt32>

    /// The global constraint count of each transition.
    @usableFromInline let constraintCounts: UnsafePointer<UInt32>

    /// The constrained global of each constraint.
    @usableFromInline let constraintGlobals: UnsafePointer<Int32>

    /// The required value of each constraint.
    @usableFromInline let constraintValues: UnsafePointer<Int32>

    /// How each node contributes to each global.
    @usableFromInline let contributionKinds: UnsafePointer<UInt8>

    /// The value each node contributes to each global.
    @usableFromInline let contributionValues: UnsafePointer<Int32>

    /// The visited-table hash, identical to the shader's `hashKey`.
    @inlinable
    static func hash(_ value: UInt64) -> UInt32 {
        var key = value
        key ^= key >> 33
        key &*= 0xff51_afd7_ed55_8ccd
        key ^= key >> 33
        key &*= 0xc4ce_b9fe_1a85_ec53
        key ^= key >> 33
        return UInt32(truncatingIfNeeded: key)
    }

    /// Insert candidates into the visited table, writing each candidate's node id to `destinations`.
    ///
    /// The caller must ensure `nodeKeys` and the table have room for every candidate.
    @inlinable
    static func deduplicate(
        candidates: UnsafePointer<UInt64>,
        count: Int,
        destinations: UnsafeMutablePointer<UInt32>,
        table: inout FrontierVisitedTable
    ) {
        for index in 0..<count {
            let key = candidates[index]
            let hash = Self.hash(key)
            var probe: UInt32 = 0
            while true {
                let slot = Int((hash &+ probe) & table.mask)
                let id = table.ids[slot]
                if id == Self.empty {
                    table.keys[slot] = key
                    table.ids[slot] = table.nodeCount
                    table.nodeKeys[Int(table.nodeCount)] = key
                    destinations[index] = table.nodeCount
                    table.nodeCount += 1
                    break
                }
                if table.keys[slot] == key {
                    destinations[index] = id
                    break
                }
                probe &+= 1
            }
        }
    }

    /// Count each source's valid successors, mirroring the `countSuccessors` shader.
    ///
    /// - Returns: The shader's error flags.
    func count(
        keys: UnsafePointer<UInt64>,
        count: Int,
        scratch: UnsafeMutablePointer<UInt32>,
        counts: UnsafeMutablePointer<UInt32>,
        totals: UnsafeMutablePointer<UInt32>
    ) -> UInt32 {
        var flags: UInt32 = 0
        var nodeIDs = [Int](repeating: 0, count: self.instanceCount)
        var globals = [Int32](repeating: -1, count: self.globalCount)
        for local in 0..<count {
            let key = keys[local]
            for index in 0..<self.instanceCount {
                nodeIDs[index] = Int((key >> UInt64(self.shifts[index])) & self.masks[index])
            }
            flags |= self.resolveGlobals(nodeIDs: nodeIDs, into: &globals)
            var total: UInt64 = 1
            for index in 0..<self.instanceCount {
                let node = Int(self.nodeBase[index]) + nodeIDs[index]
                if self.edgeCounts[node] == 0 { flags |= Self.emptyEdges }
                let row = local * self.instanceCount + index
                let valid = self.validSuccessors(
                    node: node,
                    globals: globals,
                    into: scratch + row * self.maxEdges
                )
                counts[row] = UInt32(valid)
                total = min(total * UInt64(valid), UInt64(UInt32.max))
            }
            totals[local] = UInt32(total)
            if total == 0 { flags |= Self.noSuccessors }
        }
        return flags
    }

    /// Write the candidate keys of `sources`, mirroring the `generateCandidates` shader's order.
    ///
    /// - Returns: The number of candidates written.
    @inlinable
    func generate(
        sources: Range<Int>,
        totals: UnsafePointer<UInt32>,
        counts: UnsafePointer<UInt32>,
        scratch: UnsafePointer<UInt32>,
        candidates: UnsafeMutablePointer<UInt64>
    ) -> Int {
        var written = 0
        for local in sources {
            for combination in 0..<Int(totals[local]) {
                var remainder = combination
                var key: UInt64 = 0
                for index in 0..<self.instanceCount {
                    let row = local * self.instanceCount + index
                    let choices = Int(counts[row])
                    key |=
                        UInt64(scratch[row * self.maxEdges + remainder % choices])
                        << UInt64(self.shifts[index])
                    remainder /= choices
                }
                candidates[written] = key
                written += 1
            }
        }
        return written
    }

    /// Resolve each global's current value, preferring dominant contributions.
    private func resolveGlobals(nodeIDs: [Int], into globals: inout [Int32]) -> UInt32 {
        var flags: UInt32 = 0
        for global in 0..<self.globalCount {
            var dominant: Int32 = -1
            var special: Int32 = -1
            var conflict = false
            for index in 0..<self.instanceCount {
                let slot = (Int(self.nodeBase[index]) + nodeIDs[index]) * self.globalCount + global
                let kind = self.contributionKinds[slot]
                if kind == 1 {
                    dominant = self.contributionValues[slot]
                    break
                }
                guard kind == 2 else { continue }
                let value = self.contributionValues[slot]
                if special < 0 {
                    special = value
                } else if special != value {
                    conflict = true
                }
            }
            if dominant < 0 && conflict { flags |= Self.conflictingGlobals }
            globals[global] = dominant >= 0 ? dominant : special
        }
        return flags
    }

    /// Write a node's transitions that satisfy its static and global constraints.
    private func validSuccessors(
        node: Int,
        globals: [Int32],
        into output: UnsafeMutablePointer<UInt32>
    ) -> Int {
        let start = Int(self.edgeStarts[node])
        var count = 0
        for edge in start..<(start + Int(self.edgeCounts[node]))
        where self.isValid(edge: edge, globals: globals) {
            output[count] = self.edgeTargets[edge]
            count += 1
        }
        return count
    }

    /// Whether a transition is enabled under the current global values.
    private func isValid(edge: Int, globals: [Int32]) -> Bool {
        guard self.edgeStatic[edge] != 0 else { return false }
        let start = Int(self.constraintStarts[edge])
        for constraint in start..<(start + Int(self.constraintCounts[edge])) {
            let current = globals[Int(self.constraintGlobals[constraint])]
            if current >= 0 && current != self.constraintValues[constraint] { return false }
        }
        return true
    }
}
