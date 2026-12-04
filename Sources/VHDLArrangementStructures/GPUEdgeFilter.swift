#if canImport(Metal)
import Foundation
import Metal
import VHDLKripkeStructures
import VHDLMachines
import VHDLParsing

/// Evaluates `Edge.hasSameGlobals` for batches of jobs on the GPU.
///
/// The edge conditions that depend only on the source node are resolved once on the CPU. The conditions
/// that depend on the global state are encoded as `(global, value)` integer constraints and checked by a
/// compute kernel.
final class GPUEdgeFilter {

    /// The Metal source for the filter kernel.
    private static let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct Params {
            uint instanceCount;
            uint globalCount;
            uint maxEdges;
            uint slotCount;
        };

        kernel void filterEdges(
            constant Params &params [[buffer(0)]],
            device const uint *slotSources [[buffer(1)]],
            device const int *jobGlobals [[buffer(2)]],
            device const uint *nodeEdgeStart [[buffer(3)]],
            device const uint *nodeEdgeCount [[buffer(4)]],
            device const uchar *edgeStaticValid [[buffer(5)]],
            device const uint *edgeConstraintStart [[buffer(6)]],
            device const uint *edgeConstraintCount [[buffer(7)]],
            device const int *constraintGlobal [[buffer(8)]],
            device const int *constraintValue [[buffer(9)]],
            device uchar *output [[buffer(10)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            uint slot = gid.x;
            uint edge = gid.y;
            if (slot >= params.slotCount || edge >= params.maxEdges) {
                return;
            }
            uint job = slot / params.instanceCount;
            uint source = slotSources[slot];
            uchar result = 0;
            if (edge < nodeEdgeCount[source]) {
                uint index = nodeEdgeStart[source] + edge;
                bool valid = edgeStaticValid[index] != 0;
                uint start = edgeConstraintStart[index];
                uint count = edgeConstraintCount[index];
                for (uint i = 0; valid && i < count; i++) {
                    int current = jobGlobals[job * params.globalCount + uint(constraintGlobal[start + i])];
                    if (current >= 0 && current != constraintValue[start + i]) {
                        valid = false;
                    }
                }
                result = valid ? 1 : 0;
            }
            output[slot * params.maxEdges + edge] = result;
        }
        """

    /// The kernel parameters. Must match `Params` in the shader.
    private struct Params {
        var instanceCount: UInt32
        var globalCount: UInt32
        var maxEdges: UInt32
        var slotCount: UInt32
    }

    /// The GPU.
    private let device: MTLDevice

    /// The queue used to submit work.
    private let queue: MTLCommandQueue

    /// The compiled kernel.
    private let pipeline: MTLComputePipelineState

    /// The kripke structure node ids for each instance.
    private let sourceIds: [MachineInstance: [Node: UInt32]]

    /// The index of each global variable in a job's global vector.
    private let globalIndex: [ArrangementVariableName: Int]

    /// Integer identifiers for signal values.
    private var valueIds: [SignalLiteral: Int32]

    /// The largest number of edges leaving any node.
    private let maxEdges: Int

    /// The number of edges leaving each node id.
    private let nodeEdgeCounts: [UInt32]

    private let nodeEdgeStart: MTLBuffer
    private let nodeEdgeCount: MTLBuffer
    private let edgeStaticValid: MTLBuffer
    private let edgeConstraintStart: MTLBuffer
    private let edgeConstraintCount: MTLBuffer
    private let constraintGlobal: MTLBuffer
    private let constraintValue: MTLBuffer

    /// The arrangement's global variables, in job-vector order.
    private let globals: [ArrangementVariableName]

    /// Create the filter, returning `nil` when no usable GPU is available.
    init?(arrangement: Arrangement, kripkeStructures: [MachineInstance: KripkeStructure]) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
            let library = try? device.makeLibrary(source: Self.source, options: nil),
            let function = library.makeFunction(name: "filterEdges"),
            let pipeline = try? device.makeComputePipelineState(function: function)
        else {
            return nil
        }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        let globals = arrangement.globalVariables.sorted()
        let globalIndex = Dictionary(uniqueKeysWithValues: globals.enumerated().map { ($1, $0) })
        var valueIds: [SignalLiteral: Int32] = [:]
        func valueId(_ value: SignalLiteral) -> Int32 {
            if let id = valueIds[value] {
                return id
            }
            let id = Int32(valueIds.count)
            valueIds[value] = id
            return id
        }
        var sourceIds: [MachineInstance: [Node: UInt32]] = [:]
        var maxEdges = 0
        var nodeEdgeStart: [UInt32] = []
        var nodeEdgeCount: [UInt32] = []
        var edgeStaticValid: [UInt8] = []
        var edgeConstraintStart: [UInt32] = []
        var edgeConstraintCount: [UInt32] = []
        var constraintGlobal: [Int32] = []
        var constraintValue: [Int32] = []
        let globalSet = arrangement.globalVariables
        for (instance, structure) in kripkeStructures {
            let externals = arrangement.externals(instance: instance)
            let reverseMapping = arrangement.reverseExternalMappings[instance.name]
            var ids: [Node: UInt32] = [:]
            for (node, edges) in structure.edges {
                ids[node] = UInt32(nodeEdgeStart.count)
                nodeEdgeStart.append(UInt32(edgeStaticValid.count))
                nodeEdgeCount.append(UInt32(edges.count))
                maxEdges = max(maxEdges, edges.count)
                for edge in edges {
                    var isValid = true
                    let constraintStart = constraintGlobal.count
                    let target = edge.target
                    for (key, value) in target.properties {
                        guard let external = externals[key] else {
                            continue
                        }
                        switch target.type {
                        case .read:
                            switch external.mode {
                            case .output:
                                guard let previous = node.properties[key] else {
                                    fatalError(
                                        "Failed to find previous value for key \(key) in previous state."
                                    )
                                }
                                isValid = isValid && value == previous
                            default:
                                guard let name = reverseMapping?[key] else {
                                    fatalError("Failed to find external value for key \(key).")
                                }
                                if globalSet.contains(name), let index = globalIndex[name] {
                                    constraintGlobal.append(Int32(index))
                                    constraintValue.append(valueId(value))
                                }
                            }
                        case .write:
                            switch external.mode {
                            case .input:
                                guard let previous = node.properties[key] else {
                                    fatalError(
                                        "Failed to find previous value for key \(key) in previous state."
                                    )
                                }
                                isValid = isValid && value == previous
                            default:
                                break
                            }
                        }
                    }
                    edgeStaticValid.append(isValid ? 1 : 0)
                    edgeConstraintStart.append(UInt32(constraintStart))
                    edgeConstraintCount.append(UInt32(constraintGlobal.count - constraintStart))
                }
            }
            sourceIds[instance] = ids
        }
        guard let nodeEdgeStartBuffer = Self.makeBuffer(device, nodeEdgeStart),
            let nodeEdgeCountBuffer = Self.makeBuffer(device, nodeEdgeCount),
            let edgeStaticValidBuffer = Self.makeBuffer(device, edgeStaticValid),
            let edgeConstraintStartBuffer = Self.makeBuffer(device, edgeConstraintStart),
            let edgeConstraintCountBuffer = Self.makeBuffer(device, edgeConstraintCount),
            let constraintGlobalBuffer = Self.makeBuffer(device, constraintGlobal),
            let constraintValueBuffer = Self.makeBuffer(device, constraintValue)
        else {
            return nil
        }
        self.nodeEdgeStart = nodeEdgeStartBuffer
        self.nodeEdgeCount = nodeEdgeCountBuffer
        self.edgeStaticValid = edgeStaticValidBuffer
        self.edgeConstraintStart = edgeConstraintStartBuffer
        self.edgeConstraintCount = edgeConstraintCountBuffer
        self.constraintGlobal = constraintGlobalBuffer
        self.constraintValue = constraintValueBuffer
        self.globals = globals
        self.globalIndex = globalIndex
        self.valueIds = valueIds
        self.sourceIds = sourceIds
        self.maxEdges = maxEdges
        self.nodeEdgeCounts = nodeEdgeCount
    }

    /// Compute which outgoing edges of each instance's node are valid for every job.
    ///
    /// - Returns: For each job and each instance in the job, a mask aligned with that node's edges, or `nil`
    ///   if the GPU work failed.
    func validEdges(for jobs: [Job]) -> [[[Bool]]]? {
        guard let instanceCount = jobs.first?.node.instances.count, instanceCount > 0 else {
            return jobs.map { _ in [] }
        }
        let slotCount = jobs.count * instanceCount
        let globalCount = self.globals.count
        var slotSources: [UInt32] = []
        slotSources.reserveCapacity(slotCount)
        var jobGlobals: [Int32] = []
        jobGlobals.reserveCapacity(jobs.count * globalCount)
        for job in jobs {
            for (instance, node) in zip(job.node.instances, job.node.nodes) {
                guard let id = self.sourceIds[instance]?[node] else {
                    fatalError("Edges not found for node \(node) in instance \(instance.name)")
                }
                slotSources.append(id)
            }
            var state = [Int32](repeating: -1, count: globalCount)
            for (name, value) in job.globalProperties {
                if let index = self.globalIndex[name] {
                    state[index] = self.valueId(value)
                }
            }
            jobGlobals.append(contentsOf: state)
        }
        let maxEdges = max(1, self.maxEdges)
        var params = Params(
            instanceCount: UInt32(instanceCount),
            globalCount: UInt32(globalCount),
            maxEdges: UInt32(maxEdges),
            slotCount: UInt32(slotCount)
        )
        guard let slotSourcesBuffer = Self.makeBuffer(self.device, slotSources),
            let jobGlobalsBuffer = Self.makeBuffer(self.device, jobGlobals),
            let output = self.device.makeBuffer(length: slotCount * maxEdges, options: .storageModeShared),
            let commandBuffer = self.queue.makeCommandBuffer(),
            let encoder = commandBuffer.makeComputeCommandEncoder()
        else {
            return nil
        }
        encoder.setComputePipelineState(self.pipeline)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        encoder.setBuffer(slotSourcesBuffer, offset: 0, index: 1)
        encoder.setBuffer(jobGlobalsBuffer, offset: 0, index: 2)
        encoder.setBuffer(self.nodeEdgeStart, offset: 0, index: 3)
        encoder.setBuffer(self.nodeEdgeCount, offset: 0, index: 4)
        encoder.setBuffer(self.edgeStaticValid, offset: 0, index: 5)
        encoder.setBuffer(self.edgeConstraintStart, offset: 0, index: 6)
        encoder.setBuffer(self.edgeConstraintCount, offset: 0, index: 7)
        encoder.setBuffer(self.constraintGlobal, offset: 0, index: 8)
        encoder.setBuffer(self.constraintValue, offset: 0, index: 9)
        encoder.setBuffer(output, offset: 0, index: 10)
        encoder.dispatchThreads(
            MTLSize(width: slotCount, height: maxEdges, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
        )
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else {
            return nil
        }
        let results = output.contents().bindMemory(to: UInt8.self, capacity: slotCount * maxEdges)
        return jobs.indices.map { jobIndex in
            (0..<instanceCount)
                .map { instanceIndex in
                    let slot = jobIndex * instanceCount + instanceIndex
                    let count = Int(self.nodeEdgeCounts[Int(slotSources[slot])])
                    return (0..<count).map { results[slot * maxEdges + $0] != 0 }
                }
        }
    }

    /// Fetch or create the integer identifier for a value.
    private func valueId(_ value: SignalLiteral) -> Int32 {
        if let id = self.valueIds[value] {
            return id
        }
        let id = Int32(self.valueIds.count)
        self.valueIds[value] = id
        return id
    }

    /// Create a shared buffer from an array, padding empty arrays so the allocation is valid.
    private static func makeBuffer<T>(_ device: MTLDevice, _ array: [T]) -> MTLBuffer? {
        guard !array.isEmpty else {
            return device.makeBuffer(length: MemoryLayout<T>.stride, options: .storageModeShared)
        }
        return array.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }
    }

}
#endif
