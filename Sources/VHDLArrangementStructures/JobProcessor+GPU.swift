#if canImport(Metal)
import VHDLKripkeStructures
import VHDLMachines
import VHDLParsing

/// Add GPU-accelerated graph folding.
extension JobProcessor {

    /// Fold the Kripke structures together on the GPU.
    ///
    /// - Returns: `false`, leaving the processor untouched, if the GPU cannot handle this arrangement.
    func expandOnGPU(
        arrangement: Arrangement,
        kripkeStructures: [MachineInstance: KripkeStructure],
        progress: (Int, Int) -> Void
    ) async -> Bool {
        guard let expander = GPUFrontierExpander(arrangement: arrangement, kripkeStructures: kripkeStructures)
        else {
            return false
        }
        let initialKeys = self.jobs.compactMap { expander.key(for: $0.node) }
        guard initialKeys.count == self.jobs.count else {
            return false
        }
        self.jobs = []
        let exploration = expander.explore(initialKeys: initialKeys, progress: progress)
        let instances = expander.instances
        let instanceNodes = expander.instanceNodes
        let shifts = expander.shifts
        let masks = expander.masks
        let leadCosts = expander.leadCosts
        let count = exploration.keys.count
        let nodes = await [Int](0..<count)
            .concurrentMap { index in
                let key = exploration.keys[index]
                let scopedNodes = instances.indices.map {
                    ScopedNode(
                        instance: instances[$0],
                        node: instanceNodes[$0][Int((key >> UInt64(shifts[$0])) & masks[$0])]
                    )
                }
                return Node(node: CombinedNode(scopedNodes: scopedNodes), arrangement: arrangement)
            }
        var offsets = [Int](repeating: 0, count: count + 1)
        for index in 0..<count {
            offsets[index + 1] = offsets[index] + Int(exploration.edgeCounts[index])
        }
        let edgeOffsets = offsets
        let edges = await [Int](0..<count)
            .concurrentMap { index in
                let leadId = Int(exploration.keys[index] & masks[0])
                guard let cost = leadCosts[leadId] else {
                    fatalError("Edges not found for node \(nodes[index]).")
                }
                return (edgeOffsets[index]..<edgeOffsets[index + 1])
                    .map {
                        Edge(target: nodes[Int(exploration.edgeTargets[$0])], cost: cost)
                    }
            }
        self.nodes = Set(nodes)
        self.allEdges = Dictionary(uniqueKeysWithValues: zip(nodes, edges))
        return true
    }

}
#endif
