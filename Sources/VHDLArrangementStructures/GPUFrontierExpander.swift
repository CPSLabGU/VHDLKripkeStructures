#if canImport(Metal)
import Foundation
import Metal
import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines
import VHDLParsing

// swiftlint:disable file_length type_body_length function_body_length

// swiftlint:disable type_contents_order
/// Explores the combined state space of an arrangement entirely on the GPU.
///
/// A combined node is encoded as a bit-packed `UInt64` of per-instance node ids. Each exploration step runs
/// four GPU phases: count valid successors per instance, generate the cartesian product of those successors,
/// and deduplicate against a device-resident hash table. Only the final graph is converted to `Node` and
/// `Edge` objects on the CPU.
final class GPUFrontierExpander {
    /// A bounded set of complete source lists expressed as packed keys.
    @usableFromInline typealias StoreBatch = StoreGPUBatch

    /// The raw graph produced by the exploration, indexed by combined node id.
    @usableFromInline
    struct Exploration: Sendable {

        /// The packed key of every combined node.
        @usableFromInline var keys: [UInt64] = []

        /// The number of outgoing edges of every combined node.
        @usableFromInline var edgeCounts: [UInt32] = []

        /// The target ids of all edges, grouped by source node in id order.
        @usableFromInline var edgeTargets: [UInt32] = []

    }

    /// Counters describing the most recent exploration's GPU usage.
    @usableFromInline
    struct Statistics: CustomStringConvertible {
        /// Outer exploration steps, each counting successors for one chunk of discovered nodes.
        @usableFromInline var steps = 0
        /// Steps that expanded fewer than 1,024 nodes.
        @usableFromInline var smallSteps = 0
        /// Steps whose successors were counted on the CPU.
        @usableFromInline var cpuSteps = 0
        /// Nodes expanded across all steps.
        @usableFromInline var expandedNodes = 0
        /// The largest chunk expanded in one step.
        @usableFromInline var largestStep = 0
        /// Command buffers committed, including deduplication passes and rehashes.
        @usableFromInline var submissions = 0
        /// Time spent blocked in `waitUntilCompleted`.
        @usableFromInline var gpuWait = Duration.zero

        /// A one-line summary for benchmark logs.
        @inlinable var description: String {
            let average = self.steps == 0 ? 0 : Double(self.expandedNodes) / Double(self.steps)
            let perSubmission =
                self.submissions == 0 ? Duration.zero : self.gpuWait / self.submissions
            let formattedAverage = average.formatted(
                .number.locale(Locale(identifier: "en_US")).precision(.fractionLength(1))
            )
            return
                "GPU steps: \(ProgressOutput.number(self.steps)) "
                + "(\(ProgressOutput.number(self.smallSteps)) under 1,024 nodes, "
                + "\(ProgressOutput.number(self.cpuSteps)) on CPU) | "
                + "Average nodes per step: \(formattedAverage) | "
                + "Largest step: \(ProgressOutput.number(self.largestStep)) "
                + "| Submissions: \(ProgressOutput.number(self.submissions)) | "
                + "GPU wait: \(self.gpuWait) (\(perSubmission) per submission)"
        }
    }

    /// The most instances the shader supports.
    private static let maxInstances = 64

    /// The most global variables the shader supports.
    private static let maxGlobals = 64

    /// The most candidate successors processed in one dispatch.
    private static let candidateCapacity = 1 << 22

    /// The most `UInt32` elements of valid-edge scratch space used per chunk.
    private static let scratchElements = 1 << 26

    /// The Metal source for all kernels.
    private static let source = """
        #include <metal_stdlib>
        using namespace metal;

        constant uint EMPTY = 0xFFFFFFFFu;
        #define MAX_K \(maxInstances)
        #define MAX_G \(maxGlobals)

        inline uint hashKey(ulong k) {
            k ^= k >> 33;
            k *= 0xff51afd7ed558ccdUL;
            k ^= k >> 33;
            k *= 0xc4ceb9fe1a85ec53UL;
            k ^= k >> 33;
            return uint(k);
        }

        kernel void countSuccessors(
            constant uint4 &cfg [[buffer(0)]],
            constant uint2 &chunk [[buffer(1)]],
            device const uint *shifts [[buffer(2)]],
            device const ulong *masks [[buffer(3)]],
            device const uint *nodeBase [[buffer(4)]],
            device const uint *nodeEdgeStart [[buffer(5)]],
            device const uint *nodeEdgeCount [[buffer(6)]],
            device const uint *edgeTarget [[buffer(7)]],
            device const uchar *edgeStatic [[buffer(8)]],
            device const uint *edgeConStart [[buffer(9)]],
            device const uint *edgeConCount [[buffer(10)]],
            device const int *conGlobal [[buffer(11)]],
            device const int *conValue [[buffer(12)]],
            device const uchar *contribKind [[buffer(13)]],
            device const int *contribValue [[buffer(14)]],
            device const ulong *nodeKeys [[buffer(15)]],
            device uint *scratch [[buffer(16)]],
            device uint *counts [[buffer(17)]],
            device uint *totals [[buffer(18)]],
            device atomic_uint *errors [[buffer(19)]],
            uint s [[thread_position_in_grid]]
        ) {
            if (s >= chunk.y) {
                return;
            }
            uint K = cfg.x;
            uint G = cfg.y;
            uint maxEdges = cfg.z;
            ulong key = nodeKeys[chunk.x + s];
            uint nodeIds[MAX_K];
            for (uint i = 0; i < K; i++) {
                nodeIds[i] = uint((key >> shifts[i]) & masks[i]);
            }
            int gval[MAX_G];
            for (uint g = 0; g < G; g++) {
                int dominant = -1;
                int special = -1;
                bool conflict = false;
                for (uint i = 0; i < K; i++) {
                    uint idx = (nodeBase[i] + nodeIds[i]) * G + g;
                    uchar kind = contribKind[idx];
                    if (kind == 1) {
                        dominant = contribValue[idx];
                        break;
                    }
                    if (kind == 2) {
                        int v = contribValue[idx];
                        if (special < 0) {
                            special = v;
                        } else if (special != v) {
                            conflict = true;
                        }
                    }
                }
                if (dominant < 0 && conflict) {
                    atomic_fetch_or_explicit(errors, 4u, memory_order_relaxed);
                }
                gval[g] = dominant >= 0 ? dominant : special;
            }
            ulong total = 1;
            for (uint i = 0; i < K; i++) {
                uint gn = nodeBase[i] + nodeIds[i];
                uint start = nodeEdgeStart[gn];
                uint n = nodeEdgeCount[gn];
                if (n == 0) {
                    atomic_fetch_or_explicit(errors, 1u, memory_order_relaxed);
                }
                uint base = (s * K + i) * maxEdges;
                uint c = 0;
                for (uint k = 0; k < n; k++) {
                    uint e = start + k;
                    bool valid = edgeStatic[e] != 0;
                    uint cs = edgeConStart[e];
                    uint cc = edgeConCount[e];
                    for (uint j = 0; valid && j < cc; j++) {
                        int current = gval[conGlobal[cs + j]];
                        if (current >= 0 && current != conValue[cs + j]) {
                            valid = false;
                        }
                    }
                    if (valid) {
                        scratch[base + c] = edgeTarget[e];
                        c++;
                    }
                }
                counts[s * K + i] = c;
                total *= ulong(c);
                if (total > 0xFFFFFFFFUL) {
                    total = 0xFFFFFFFFUL;
                }
            }
            totals[s] = uint(total);
            if (total == 0) {
                atomic_fetch_or_explicit(errors, 2u, memory_order_relaxed);
            }
        }

        kernel void generateCandidates(
            constant uint4 &cfg [[buffer(0)]],
            constant uint4 &p [[buffer(1)]],
            device const uint *shifts [[buffer(2)]],
            device const uint *counts [[buffer(3)]],
            device const uint *scratch [[buffer(4)]],
            device const uint *offsets [[buffer(5)]],
            device ulong *candKey [[buffer(6)]],
            device uint *candDst [[buffer(7)]],
            device uint *candProbe [[buffer(8)]],
            uint c [[thread_position_in_grid]]
        ) {
            if (c >= p.z) {
                return;
            }
            uint K = cfg.x;
            uint maxEdges = cfg.z;
            uint lo = 0;
            uint hi = p.y;
            while (hi - lo > 1) {
                uint mid = (lo + hi) / 2;
                if (offsets[mid] <= c) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
            uint s = p.x + lo;
            uint j = c - offsets[lo];
            ulong key = 0;
            for (uint i = 0; i < K; i++) {
                uint ci = counts[s * K + i];
                uint idx = j % ci;
                j /= ci;
                key |= ulong(scratch[(s * K + i) * maxEdges + idx]) << shifts[i];
            }
            candKey[c] = key;
            candDst[c] = EMPTY;
            candProbe[c] = 0;
        }

        kernel void dedupClaim(
            constant uint2 &p [[buffer(0)]],
            device const ulong *candKey [[buffer(1)]],
            device uint *candDst [[buffer(2)]],
            device uint *candProbe [[buffer(3)]],
            device const uint *tableId [[buffer(4)]],
            device const ulong *tableKey [[buffer(5)]],
            device atomic_uint *claim [[buffer(6)]],
            uint c [[thread_position_in_grid]]
        ) {
            if (c >= p.x || candDst[c] != EMPTY) {
                return;
            }
            ulong key = candKey[c];
            uint h = hashKey(key);
            uint probe = candProbe[c];
            while (true) {
                uint slot = (h + probe) & p.y;
                uint id = tableId[slot];
                if (id == EMPTY) {
                    atomic_fetch_min_explicit(&claim[slot], c, memory_order_relaxed);
                    candProbe[c] = probe;
                    return;
                }
                if (tableKey[slot] == key) {
                    candDst[c] = id;
                    return;
                }
                probe++;
            }
        }

        kernel void dedupCommit(
            constant uint2 &p [[buffer(0)]],
            device const ulong *candKey [[buffer(1)]],
            device uint *candDst [[buffer(2)]],
            device const uint *candProbe [[buffer(3)]],
            device uint *tableId [[buffer(4)]],
            device ulong *tableKey [[buffer(5)]],
            device atomic_uint *claim [[buffer(6)]],
            device ulong *nodeKeys [[buffer(7)]],
            device atomic_uint *counter [[buffer(8)]],
            device atomic_uint *pending [[buffer(9)]],
            uint c [[thread_position_in_grid]]
        ) {
            if (c >= p.x || candDst[c] != EMPTY) {
                return;
            }
            ulong key = candKey[c];
            uint slot = (hashKey(key) + candProbe[c]) & p.y;
            if (atomic_load_explicit(&claim[slot], memory_order_relaxed) == c) {
                uint id = atomic_fetch_add_explicit(counter, 1u, memory_order_relaxed);
                tableKey[slot] = key;
                tableId[slot] = id;
                nodeKeys[id] = key;
                candDst[c] = id;
            } else {
                atomic_fetch_add_explicit(pending, 1u, memory_order_relaxed);
            }
        }

        kernel void rehashClaim(
            constant uint2 &p [[buffer(0)]],
            device const ulong *nodeKeys [[buffer(1)]],
            device uint *probes [[buffer(2)]],
            device const uint *done [[buffer(3)]],
            device const uint *tableId [[buffer(4)]],
            device atomic_uint *claim [[buffer(5)]],
            uint i [[thread_position_in_grid]]
        ) {
            if (i >= p.x || done[i] != EMPTY) {
                return;
            }
            uint h = hashKey(nodeKeys[i]);
            uint probe = probes[i];
            while (tableId[(h + probe) & p.y] != EMPTY) {
                probe++;
            }
            probes[i] = probe;
            atomic_fetch_min_explicit(&claim[(h + probe) & p.y], i, memory_order_relaxed);
        }

        kernel void rehashCommit(
            constant uint2 &p [[buffer(0)]],
            device const ulong *nodeKeys [[buffer(1)]],
            device const uint *probes [[buffer(2)]],
            device uint *done [[buffer(3)]],
            device uint *tableId [[buffer(4)]],
            device ulong *tableKey [[buffer(5)]],
            device atomic_uint *claim [[buffer(6)]],
            device atomic_uint *pending [[buffer(7)]],
            uint i [[thread_position_in_grid]]
        ) {
            if (i >= p.x || done[i] != EMPTY) {
                return;
            }
            ulong key = nodeKeys[i];
            uint slot = (hashKey(key) + probes[i]) & p.y;
            if (atomic_load_explicit(&claim[slot], memory_order_relaxed) == i) {
                tableKey[slot] = key;
                tableId[slot] = i;
                done[i] = 0;
            } else {
                atomic_fetch_add_explicit(pending, 1u, memory_order_relaxed);
            }
        }
        """

    /// The instances in combined-node order.
    @usableFromInline let instances: [MachineInstance]

    /// The nodes of each instance, indexed by the instance-local node id.
    @usableFromInline let instanceNodes: [[Node]]

    /// The bit position of each instance's node id within a packed key.
    @usableFromInline let shifts: [UInt32]

    /// The bit mask of each instance's node id.
    @usableFromInline let masks: [UInt64]

    /// The cost of the first edge leaving each node of the first instance.
    @usableFromInline let leadCosts: [Cost?]

    // swiftlint:disable missing_docs

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let countPipeline: MTLComputePipelineState
    private let generatePipeline: MTLComputePipelineState
    private let claimPipeline: MTLComputePipelineState
    private let commitPipeline: MTLComputePipelineState
    private let rehashClaimPipeline: MTLComputePipelineState
    private let rehashCommitPipeline: MTLComputePipelineState

    private let config: SIMD4<UInt32>
    private let maxEdges: Int
    private let shiftsBuffer: MTLBuffer
    private let masksBuffer: MTLBuffer
    private let nodeBaseBuffer: MTLBuffer
    private let nodeEdgeStart: MTLBuffer
    private let nodeEdgeCount: MTLBuffer
    private let edgeTarget: MTLBuffer
    private let edgeStatic: MTLBuffer
    private let edgeConStart: MTLBuffer
    private let edgeConCount: MTLBuffer
    private let conGlobal: MTLBuffer
    private let conValue: MTLBuffer
    private let contribKind: MTLBuffer
    private let contribValue: MTLBuffer

    private var nodeKeys: MTLBuffer
    private var nodeCapacity: Int
    private var tableId: MTLBuffer
    private var tableKey: MTLBuffer
    private var claim: MTLBuffer
    private var tableCapacity: Int
    private let counter: MTLBuffer
    private let pending: MTLBuffer
    private let errors: MTLBuffer
    private let candKey: MTLBuffer
    private let candDst: MTLBuffer
    private let candProbe: MTLBuffer

    // swiftlint:enable missing_docs

    /// GPU usage counters for the most recent streaming exploration.
    private(set) var statistics = Statistics()

    /// The number of combined nodes discovered so far.
    private var nodeCount: Int {
        Int(self.counter.contents().load(as: UInt32.self))
    }

    // swiftlint:disable cyclomatic_complexity

    /// Create the expander, returning `nil` when the arrangement or hardware is unsupported.
    init?(arrangement: Arrangement, kripkeStructures: [MachineInstance: KripkeStructure]) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
            let library = try? device.makeLibrary(source: Self.source, options: nil)
        else {
            return nil
        }
        func pipeline(_ name: String) -> MTLComputePipelineState? {
            guard let function = library.makeFunction(name: name) else {
                return nil
            }
            return try? device.makeComputePipelineState(function: function)
        }
        guard let countPipeline = pipeline("countSuccessors"),
            let generatePipeline = pipeline("generateCandidates"),
            let claimPipeline = pipeline("dedupClaim"), let commitPipeline = pipeline("dedupCommit"),
            let rehashClaimPipeline = pipeline("rehashClaim"),
            let rehashCommitPipeline = pipeline("rehashCommit")
        else {
            return nil
        }
        let instances = arrangement.machines.keys.sorted { $0.name < $1.name }
        let globals = arrangement.globalVariables.sorted()
        guard !instances.isEmpty, instances.count <= Self.maxInstances, globals.count <= Self.maxGlobals
        else {
            return nil
        }
        let globalSet = arrangement.globalVariables
        let externalMappings = arrangement.externalMappings
        let reverseMappings = arrangement.reverseExternalMappings
        var valueIds: [SignalLiteral: Int32] = [:]
        func valueId(_ value: SignalLiteral) -> Int32 {
            if let id = valueIds[value] {
                return id
            }
            let id = Int32(valueIds.count)
            valueIds[value] = id
            return id
        }
        var instanceNodes: [[Node]] = []
        var shifts: [UInt32] = []
        var masks: [UInt64] = []
        var nodeBase: [UInt32] = []
        var nodeEdgeStart: [UInt32] = []
        var nodeEdgeCount: [UInt32] = []
        var edgeTarget: [UInt32] = []
        var edgeStatic: [UInt8] = []
        var edgeConStart: [UInt32] = []
        var edgeConCount: [UInt32] = []
        var conGlobal: [Int32] = []
        var conValue: [Int32] = []
        var contribKind: [UInt8] = []
        var contribValue: [Int32] = []
        var leadCosts: [Cost?] = []
        var maxEdges = 0
        var totalBits = 0
        for (instanceIndex, instance) in instances.enumerated() {
            guard let structure = kripkeStructures[instance] else {
                return nil
            }
            var nodes: [Node] = []
            var ids: [Node: UInt32] = [:]
            func intern(_ node: Node) {
                if ids[node] == nil {
                    ids[node] = UInt32(nodes.count)
                    nodes.append(node)
                }
            }
            structure.nodes.forEach(intern)
            structure.initialStates.forEach(intern)
            for (node, edges) in structure.edges {
                intern(node)
                edges.forEach { intern($0.target) }
            }
            guard !nodes.isEmpty else {
                return nil
            }
            let bits = max(1, UInt64.bitWidth - UInt64(nodes.count - 1).leadingZeroBitCount)
            guard totalBits + bits <= UInt64.bitWidth else {
                return nil
            }
            shifts.append(UInt32(totalBits))
            masks.append(bits == UInt64.bitWidth ? UInt64.max : (UInt64(1) << UInt64(bits)) - 1)
            totalBits += bits
            nodeBase.append(UInt32(nodeEdgeStart.count))
            let externals = arrangement.externals(instance: instance)
            let mapping = externalMappings[instance.name] ?? [:]
            let reverseMapping = reverseMappings[instance.name]
            for node in nodes {
                let edges = structure.edges[node] ?? []
                if instanceIndex == 0 {
                    leadCosts.append(edges.first?.cost)
                }
                nodeEdgeStart.append(UInt32(edgeTarget.count))
                nodeEdgeCount.append(UInt32(edges.count))
                maxEdges = max(maxEdges, edges.count)
                for edge in edges {
                    guard let target = ids[edge.target] else {
                        return nil
                    }
                    var isValid = true
                    let constraintStart = conGlobal.count
                    let targetNode = edge.target
                    for (key, value) in targetNode.properties {
                        guard let external = externals[key] else {
                            continue
                        }
                        switch targetNode.type {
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
                                if globalSet.contains(name), let index = globals.firstIndex(of: name) {
                                    conGlobal.append(Int32(index))
                                    conValue.append(valueId(value))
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
                    edgeTarget.append(target)
                    edgeStatic.append(isValid ? 1 : 0)
                    edgeConStart.append(UInt32(constraintStart))
                    edgeConCount.append(UInt32(conGlobal.count - constraintStart))
                }
                for name in globals {
                    guard let localName = mapping[name], let property = node.properties[localName],
                        let signal = externals[localName]
                    else {
                        contribKind.append(0)
                        contribValue.append(-1)
                        continue
                    }
                    var kind: UInt8 = 1
                    switch node.type {
                    case .read:
                        if signal.mode == .output {
                            kind = 2
                        }
                    case .write:
                        if signal.mode == .input {
                            kind = 2
                        }
                    }
                    contribKind.append(kind)
                    contribValue.append(valueId(property))
                }
            }
            instanceNodes.append(nodes)
        }
        let device2 = device
        func buffer<T>(_ array: [T]) -> MTLBuffer? {
            guard !array.isEmpty else {
                return device2.makeBuffer(length: MemoryLayout<T>.stride, options: .storageModeShared)
            }
            return array.withUnsafeBytes {
                // swiftlint:disable:next force_unwrapping
                device2.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }
        }
        func empty(_ length: Int) -> MTLBuffer? {
            device2.makeBuffer(length: max(length, 4), options: .storageModeShared)
        }
        let initialNodeCapacity = 1 << 16
        let initialTableCapacity = 1 << 18
        guard let shiftsBuffer = buffer(shifts), let masksBuffer = buffer(masks),
            let nodeBaseBuffer = buffer(nodeBase), let nodeEdgeStartBuffer = buffer(nodeEdgeStart),
            let nodeEdgeCountBuffer = buffer(nodeEdgeCount), let edgeTargetBuffer = buffer(edgeTarget),
            let edgeStaticBuffer = buffer(edgeStatic), let edgeConStartBuffer = buffer(edgeConStart),
            let edgeConCountBuffer = buffer(edgeConCount), let conGlobalBuffer = buffer(conGlobal),
            let conValueBuffer = buffer(conValue), let contribKindBuffer = buffer(contribKind),
            let contribValueBuffer = buffer(contribValue),
            let nodeKeys = empty(initialNodeCapacity * 8), let tableId = empty(initialTableCapacity * 4),
            let tableKey = empty(initialTableCapacity * 8), let claim = empty(initialTableCapacity * 4),
            let counter = empty(4), let pending = empty(4), let errors = empty(4),
            let candKey = empty(Self.candidateCapacity * 8), let candDst = empty(Self.candidateCapacity * 4),
            let candProbe = empty(Self.candidateCapacity * 4)
        else {
            return nil
        }
        self.device = device
        self.queue = queue
        self.countPipeline = countPipeline
        self.generatePipeline = generatePipeline
        self.claimPipeline = claimPipeline
        self.commitPipeline = commitPipeline
        self.rehashClaimPipeline = rehashClaimPipeline
        self.rehashCommitPipeline = rehashCommitPipeline
        self.instances = instances
        self.instanceNodes = instanceNodes
        self.shifts = shifts
        self.masks = masks
        self.leadCosts = leadCosts
        self.maxEdges = max(1, maxEdges)
        self.config = SIMD4<UInt32>(
            UInt32(instances.count),
            UInt32(globals.count),
            UInt32(max(1, maxEdges)),
            0
        )
        self.shiftsBuffer = shiftsBuffer
        self.masksBuffer = masksBuffer
        self.nodeBaseBuffer = nodeBaseBuffer
        self.nodeEdgeStart = nodeEdgeStartBuffer
        self.nodeEdgeCount = nodeEdgeCountBuffer
        self.edgeTarget = edgeTargetBuffer
        self.edgeStatic = edgeStaticBuffer
        self.edgeConStart = edgeConStartBuffer
        self.edgeConCount = edgeConCountBuffer
        self.conGlobal = conGlobalBuffer
        self.conValue = conValueBuffer
        self.contribKind = contribKindBuffer
        self.contribValue = contribValueBuffer
        self.nodeKeys = nodeKeys
        self.nodeCapacity = initialNodeCapacity
        self.tableId = tableId
        self.tableKey = tableKey
        self.claim = claim
        self.tableCapacity = initialTableCapacity
        self.counter = counter
        self.pending = pending
        self.errors = errors
        self.candKey = candKey
        self.candDst = candDst
        self.candProbe = candProbe
    }

    // swiftlint:enable cyclomatic_complexity

    /// The packed key of a combined node, or `nil` if it contains nodes unknown to the expander.
    @inlinable
    func key(for node: CombinedNode) -> UInt64? {
        guard node.instances == self.instances else {
            return nil
        }
        var key: UInt64 = 0
        for index in self.instances.indices {
            guard let id = self.instanceNodes[index].firstIndex(of: node.nodes[index]) else {
                return nil
            }
            key |= UInt64(id) << UInt64(self.shifts[index])
        }
        return key
    }

    /// Explore every combined node reachable from the initial keys.
    ///
    /// - Parameters:
    ///   - initialKeys: The packed keys of the initial nodes.
    ///   - progress: Called with the number of discovered-but-unexpanded nodes and the number expanded.
    func explore(initialKeys: [UInt64], progress: (Int, Int) -> Void) -> Exploration {
        self.counter.contents().storeBytes(of: 0, as: UInt32.self)
        memset(self.tableId.contents(), 0xFF, self.tableCapacity * 4)
        memset(self.claim.contents(), 0xFF, self.tableCapacity * 4)
        var offset = 0
        while offset < initialKeys.count {
            let count = min(Self.candidateCapacity, initialKeys.count - offset)
            self.ensureCapacity(additional: count)
            let keys = self.candKey.contents().bindMemory(to: UInt64.self, capacity: count)
            for index in 0..<count {
                keys[index] = initialKeys[offset + index]
            }
            let dst = self.candDst.contents().bindMemory(to: UInt32.self, capacity: count)
            let probe = self.candProbe.contents().bindMemory(to: UInt32.self, capacity: count)
            for index in 0..<count {
                dst[index] = UInt32.max
                probe[index] = 0
            }
            self.deduplicate(count: count)
            offset += count
        }
        let instanceCount = self.instances.count
        let chunkLimit = max(1, min(1 << 20, Self.scratchElements / (instanceCount * self.maxEdges)))
        var chunkCapacity = max(1, min(chunkLimit, self.nodeCount))
        var scratch = self.makeBuffer(length: chunkCapacity * instanceCount * self.maxEdges * 4)
        var counts = self.makeBuffer(length: chunkCapacity * instanceCount * 4)
        var totals = self.makeBuffer(length: chunkCapacity * 4)
        var offsets = self.makeBuffer(length: (chunkCapacity + 1) * 4)
        var config = self.config
        var result = Exploration()
        var processed = 0
        while processed < self.nodeCount {
            let chunk = min(chunkLimit, self.nodeCount - processed)
            if chunk > chunkCapacity {
                chunkCapacity = min(chunkLimit, max(chunk, chunkCapacity * 2))
                scratch = self.makeBuffer(length: chunkCapacity * instanceCount * self.maxEdges * 4)
                counts = self.makeBuffer(length: chunkCapacity * instanceCount * 4)
                totals = self.makeBuffer(length: chunkCapacity * 4)
                offsets = self.makeBuffer(length: (chunkCapacity + 1) * 4)
            }
            self.errors.contents().storeBytes(of: 0, as: UInt32.self)
            var chunkParams = SIMD2<UInt32>(UInt32(processed), UInt32(chunk))
            self.run { encoder in
                encoder.setComputePipelineState(self.countPipeline)
                encoder.setBytes(&config, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 0)
                encoder.setBytes(&chunkParams, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
                let buffers: [MTLBuffer] = [
                    self.shiftsBuffer, self.masksBuffer, self.nodeBaseBuffer, self.nodeEdgeStart,
                    self.nodeEdgeCount, self.edgeTarget, self.edgeStatic, self.edgeConStart,
                    self.edgeConCount, self.conGlobal, self.conValue, self.contribKind, self.contribValue,
                    self.nodeKeys, scratch, counts, totals, self.errors,
                ]
                for (index, buffer) in buffers.enumerated() {
                    encoder.setBuffer(buffer, offset: 0, index: index + 2)
                }
                self.dispatch(encoder, self.countPipeline, chunk)
            }
            self.checkErrors()
            let totalsPointer = totals.contents().bindMemory(to: UInt32.self, capacity: chunk)
            let offsetsPointer = offsets.contents().bindMemory(to: UInt32.self, capacity: chunk + 1)
            var start = 0
            while start < chunk {
                var end = start
                var cumulative = 0
                offsetsPointer[0] = 0
                while end < chunk, cumulative + Int(totalsPointer[end]) <= Self.candidateCapacity {
                    cumulative += Int(totalsPointer[end])
                    offsetsPointer[end - start + 1] = UInt32(cumulative)
                    end += 1
                }
                guard end > start else {
                    fatalError("A combined node has too many successors to process on the GPU.")
                }
                self.ensureCapacity(additional: cumulative)
                var generateParams = SIMD4<UInt32>(
                    UInt32(start),
                    UInt32(end - start),
                    UInt32(cumulative),
                    0
                )
                self.run { encoder in
                    encoder.setComputePipelineState(self.generatePipeline)
                    encoder.setBytes(&config, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 0)
                    encoder.setBytes(
                        &generateParams,
                        length: MemoryLayout<SIMD4<UInt32>>.stride,
                        index: 1
                    )
                    let buffers: [MTLBuffer] = [
                        self.shiftsBuffer, counts, scratch, offsets, self.candKey, self.candDst,
                        self.candProbe,
                    ]
                    for (index, buffer) in buffers.enumerated() {
                        encoder.setBuffer(buffer, offset: 0, index: index + 2)
                    }
                    self.dispatch(encoder, self.generatePipeline, cumulative)
                }
                self.deduplicate(count: cumulative)
                result.edgeCounts.append(
                    contentsOf: UnsafeBufferPointer(start: totalsPointer + start, count: end - start)
                )
                let dst = self.candDst.contents().bindMemory(to: UInt32.self, capacity: cumulative)
                result.edgeTargets.append(contentsOf: UnsafeBufferPointer(start: dst, count: cumulative))
                start = end
            }
            processed += chunk
            progress(self.nodeCount - processed, processed)
        }
        let keys = self.nodeKeys.contents().bindMemory(to: UInt64.self, capacity: self.nodeCount)
        result.keys = Array(UnsafeBufferPointer(start: keys, count: self.nodeCount))
        return result
    }

    /// Fail with the same diagnostics as the CPU implementation.
    private func checkErrors() {
        let flags = self.errors.contents().load(as: UInt32.self)
        if flags & 1 != 0 {
            fatalError("Edges are either empty or have inconsistent costs for a combined node.")
        }
        if flags & 2 != 0 {
            fatalError("Result for source node contains no jobs or edges.")
        }
        if flags & 4 != 0 {
            fatalError("Conflicting properties for an external variable.")
        }
    }

    /// Insert the candidates in `candKey` into the visited table, writing each candidate's node id to
    /// `candDst`.
    private func deduplicate(count: Int) {
        guard count > 0 else {
            return
        }
        var params = SIMD2<UInt32>(UInt32(count), UInt32(self.tableCapacity - 1))
        repeat {
            self.pending.contents().storeBytes(of: 0, as: UInt32.self)
            self.run { encoder in
                encoder.setComputePipelineState(self.claimPipeline)
                encoder.setBytes(&params, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
                let claimBuffers: [MTLBuffer] = [
                    self.candKey, self.candDst, self.candProbe, self.tableId, self.tableKey, self.claim,
                ]
                for (index, buffer) in claimBuffers.enumerated() {
                    encoder.setBuffer(buffer, offset: 0, index: index + 1)
                }
                self.dispatch(encoder, self.claimPipeline, count)
                encoder.setComputePipelineState(self.commitPipeline)
                encoder.setBytes(&params, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
                let commitBuffers: [MTLBuffer] = [
                    self.candKey, self.candDst, self.candProbe, self.tableId, self.tableKey, self.claim,
                    self.nodeKeys, self.counter, self.pending,
                ]
                for (index, buffer) in commitBuffers.enumerated() {
                    encoder.setBuffer(buffer, offset: 0, index: index + 1)
                }
                self.dispatch(encoder, self.commitPipeline, count)
            }
        } while self.pending.contents().load(as: UInt32.self) > 0
    }

    /// Make room for `additional` new nodes, growing the node store and rehashing the table as needed.
    private func ensureCapacity(additional: Int) {
        let needed = self.nodeCount + additional
        if self.nodeCapacity < needed {
            let capacity = max(needed, self.nodeCapacity * 2)
            let buffer = self.makeBuffer(length: capacity * 8)
            memcpy(buffer.contents(), self.nodeKeys.contents(), self.nodeCount * 8)
            self.nodeKeys = buffer
            self.nodeCapacity = capacity
        }
        guard self.tableCapacity < 2 * needed else {
            return
        }
        let capacity = 1 << (Int.bitWidth - (2 * needed - 1).leadingZeroBitCount)
        self.tableId = self.makeBuffer(length: capacity * 4)
        self.tableKey = self.makeBuffer(length: capacity * 8)
        self.claim = self.makeBuffer(length: capacity * 4)
        memset(self.tableId.contents(), 0xFF, capacity * 4)
        memset(self.claim.contents(), 0xFF, capacity * 4)
        self.tableCapacity = capacity
        let count = self.nodeCount
        guard count > 0 else {
            return
        }
        let probes = self.makeBuffer(length: count * 4)
        let done = self.makeBuffer(length: count * 4)
        memset(probes.contents(), 0, count * 4)
        memset(done.contents(), 0xFF, count * 4)
        var params = SIMD2<UInt32>(UInt32(count), UInt32(capacity - 1))
        repeat {
            self.pending.contents().storeBytes(of: 0, as: UInt32.self)
            self.run { encoder in
                encoder.setComputePipelineState(self.rehashClaimPipeline)
                encoder.setBytes(&params, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
                let claimBuffers: [MTLBuffer] = [self.nodeKeys, probes, done, self.tableId, self.claim]
                for (index, buffer) in claimBuffers.enumerated() {
                    encoder.setBuffer(buffer, offset: 0, index: index + 1)
                }
                self.dispatch(encoder, self.rehashClaimPipeline, count)
                encoder.setComputePipelineState(self.rehashCommitPipeline)
                encoder.setBytes(&params, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
                let commitBuffers: [MTLBuffer] = [
                    self.nodeKeys, probes, done, self.tableId, self.tableKey, self.claim, self.pending,
                ]
                for (index, buffer) in commitBuffers.enumerated() {
                    encoder.setBuffer(buffer, offset: 0, index: index + 1)
                }
                self.dispatch(encoder, self.rehashCommitPipeline, count)
            }
        } while self.pending.contents().load(as: UInt32.self) > 0
    }

    /// Allocate a zero-copy shared buffer.
    private func makeBuffer(length: Int) -> MTLBuffer {
        guard let buffer = self.device.makeBuffer(length: max(length, 4), options: .storageModeShared) else {
            fatalError(
                "Failed to allocate \(length) bytes on the GPU "
                    + "(max buffer length \(self.device.maxBufferLength), "
                    + "discovered nodes \(self.nodeCount))."
            )
        }
        return buffer
    }

    /// Dispatch a one-dimensional grid.
    private func dispatch(
        _ encoder: MTLComputeCommandEncoder,
        _ pipeline: MTLComputePipelineState,
        _ count: Int
    ) {
        guard count > 0 else {
            return
        }
        encoder.dispatchThreads(
            MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(
                width: min(pipeline.maxTotalThreadsPerThreadgroup, 256),
                height: 1,
                depth: 1
            )
        )
    }

    /// A typed view of a shared buffer's contents.
    private static func pointer<Element>(_ buffer: MTLBuffer, _: Element.Type) -> UnsafeMutablePointer<
        Element
    > {
        buffer.contents()
            .bindMemory(to: Element.self, capacity: max(1, buffer.length / MemoryLayout<Element>.stride))
    }

    /// CPU kernels reading the same immutable component tables as the shaders.
    private func cpuKernels() -> FrontierKernels {
        FrontierKernels(
            instanceCount: self.instances.count,
            globalCount: Int(self.config.y),
            maxEdges: self.maxEdges,
            shifts: Self.pointer(self.shiftsBuffer, UInt32.self),
            masks: Self.pointer(self.masksBuffer, UInt64.self),
            nodeBase: Self.pointer(self.nodeBaseBuffer, UInt32.self),
            edgeStarts: Self.pointer(self.nodeEdgeStart, UInt32.self),
            edgeCounts: Self.pointer(self.nodeEdgeCount, UInt32.self),
            edgeTargets: Self.pointer(self.edgeTarget, UInt32.self),
            edgeStatic: Self.pointer(self.edgeStatic, UInt8.self),
            constraintStarts: Self.pointer(self.edgeConStart, UInt32.self),
            constraintCounts: Self.pointer(self.edgeConCount, UInt32.self),
            constraintGlobals: Self.pointer(self.conGlobal, Int32.self),
            constraintValues: Self.pointer(self.conValue, Int32.self),
            contributionKinds: Self.pointer(self.contribKind, UInt8.self),
            contributionValues: Self.pointer(self.contribValue, Int32.self)
        )
    }

    /// Encode and execute a command buffer, waiting for it to finish.
    private func run(_ encode: (MTLComputeCommandEncoder) -> Void) {
        // Command buffers and encoders are autoreleased; long loops never drain the ambient pool.
        autoreleasepool {
            guard let commandBuffer = self.queue.makeCommandBuffer(),
                let encoder = commandBuffer.makeComputeCommandEncoder()
            else {
                fatalError("Failed to create a GPU command buffer.")
            }
            encode(encoder)
            encoder.endEncoding()
            commandBuffer.commit()
            let start = ContinuousClock.now
            commandBuffer.waitUntilCompleted()
            self.statistics.gpuWait += start.duration(to: .now)
            self.statistics.submissions += 1
            guard commandBuffer.status == .completed else {
                fatalError("GPU command failed: \(String(describing: commandBuffer.error))")
            }
        }
    }

    /// Create GPU resources from compact store-prepared tables without retaining Node arrays.
    convenience init?(storeInput input: StoreGPUInput) {
        self.init(preparedStoreInput: input)
    }

    /// Initialize the shared kernels and buffers for store-only exploration.
    private init?(preparedStoreInput input: StoreGPUInput) {
        guard !input.instances.isEmpty, input.maxEdges <= Self.scratchElements / input.instances.count,
            let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
            let library = try? device.makeLibrary(source: Self.source, options: nil)
        else { return nil }
        func pipeline(_ name: String) -> MTLComputePipelineState? {
            guard let function = library.makeFunction(name: name) else { return nil }
            return try? device.makeComputePipelineState(function: function)
        }
        func buffer<Element>(_ values: [Element]) -> MTLBuffer? {
            if values.isEmpty {
                return device.makeBuffer(length: MemoryLayout<Element>.stride, options: .storageModeShared)
            }
            return values.withUnsafeBytes { bytes in
                guard let address = bytes.baseAddress else { return nil }
                return device.makeBuffer(bytes: address, length: bytes.count, options: .storageModeShared)
            }
        }
        func empty(_ length: Int) -> MTLBuffer? {
            device.makeBuffer(length: max(4, length), options: .storageModeShared)
        }
        let nodeCapacity = 1 << 16
        let tableCapacity = 1 << 18
        guard let countPipeline = pipeline("countSuccessors"),
            let generatePipeline = pipeline("generateCandidates"),
            let claimPipeline = pipeline("dedupClaim"), let commitPipeline = pipeline("dedupCommit"),
            let rehashClaimPipeline = pipeline("rehashClaim"),
            let rehashCommitPipeline = pipeline("rehashCommit"),
            let shiftsBuffer = buffer(input.shifts), let masksBuffer = buffer(input.masks),
            let nodeBaseBuffer = buffer(input.nodeBase), let nodeEdgeStart = buffer(input.edgeStarts),
            let nodeEdgeCount = buffer(input.edgeCounts), let edgeTarget = buffer(input.edgeTargets),
            let edgeStatic = buffer(input.edgeStatic), let edgeConStart = buffer(input.constraintStarts),
            let edgeConCount = buffer(input.constraintCounts),
            let conGlobal = buffer(input.constraintGlobals),
            let conValue = buffer(input.constraintValues), let contribKind = buffer(input.contributionKinds),
            let contribValue = buffer(input.contributionValues), let nodeKeys = empty(nodeCapacity * 8),
            let tableId = empty(tableCapacity * 4), let tableKey = empty(tableCapacity * 8),
            let claim = empty(tableCapacity * 4), let counter = empty(4), let pending = empty(4),
            let errors = empty(4),
            let candKey = empty(Self.candidateCapacity * 8), let candDst = empty(Self.candidateCapacity * 4),
            let candProbe = empty(Self.candidateCapacity * 4)
        else { return nil }
        self.device = device
        self.queue = queue
        self.countPipeline = countPipeline
        self.generatePipeline = generatePipeline
        self.claimPipeline = claimPipeline
        self.commitPipeline = commitPipeline
        self.rehashClaimPipeline = rehashClaimPipeline
        self.rehashCommitPipeline = rehashCommitPipeline
        self.instances = input.instances
        self.instanceNodes = []
        self.shifts = input.shifts
        self.masks = input.masks
        self.leadCosts = input.leadCosts
        self.maxEdges = input.maxEdges
        self.config = SIMD4<UInt32>(
            UInt32(input.instances.count),
            UInt32(input.globalCount),
            UInt32(input.maxEdges),
            0
        )
        self.shiftsBuffer = shiftsBuffer
        self.masksBuffer = masksBuffer
        self.nodeBaseBuffer = nodeBaseBuffer
        self.nodeEdgeStart = nodeEdgeStart
        self.nodeEdgeCount = nodeEdgeCount
        self.edgeTarget = edgeTarget
        self.edgeStatic = edgeStatic
        self.edgeConStart = edgeConStart
        self.edgeConCount = edgeConCount
        self.conGlobal = conGlobal
        self.conValue = conValue
        self.contribKind = contribKind
        self.contribValue = contribValue
        self.nodeKeys = nodeKeys
        self.nodeCapacity = nodeCapacity
        self.tableId = tableId
        self.tableKey = tableKey
        self.claim = claim
        self.tableCapacity = tableCapacity
        self.counter = counter
        self.pending = pending
        self.errors = errors
        self.candKey = candKey
        self.candDst = candDst
        self.candProbe = candProbe
    }

    // The full streaming pipeline is kept together to preserve its staged buffer lifecycle.
    /// Retain packed output in GPU buffers until resource pressure or exploration completion.
    func exploreStreaming(  // swiftlint:disable:this cyclomatic_complexity
        initialKeys: [UInt64],
        isolation: isolated (any Actor)? = #isolation,
        outputCacheBudget: Int? = nil,
        cpuFrontierLimit: Int = 1024,
        progress: (Int, Int) async -> Void = { _, _ in },
        beginWrite: (StoreGPUWriteReason, Int, Int, Int) async -> Void = { _, _, _, _ in },
        resumeExploration: (Int, Int) async -> Void = { _, _ in },
        sink: (StoreBatch) async throws -> Void
    ) async throws {  // swiftlint:disable:this cyclomatic_complexity
        if let outputCacheBudget, outputCacheBudget < 0 {
            throw StorageError.invalidInput(message: "GPU output cache budget cannot be negative.")
        }
        let kernels = self.cpuKernels()
        let cpuCandidateLimit = cpuFrontierLimit > Int.max / 16 ? Int.max : cpuFrontierLimit * 16
        self.statistics = Statistics()
        self.counter.contents().storeBytes(of: 0, as: UInt32.self)
        memset(self.tableId.contents(), 0xFF, self.tableCapacity * 4)
        memset(self.claim.contents(), 0xFF, self.tableCapacity * 4)
        var offset = 0
        while offset < initialKeys.count {
            try Task.checkCancellation()
            let count = min(Self.candidateCapacity, initialKeys.count - offset)
            self.ensureCapacity(additional: count)
            let keys = self.candKey.contents().bindMemory(to: UInt64.self, capacity: count)
            let dst = self.candDst.contents().bindMemory(to: UInt32.self, capacity: count)
            let probe = self.candProbe.contents().bindMemory(to: UInt32.self, capacity: count)
            for index in 0..<count {
                keys[index] = initialKeys[offset + index]
                dst[index] = .max
                probe[index] = 0
            }
            self.deduplicate(count: count)
            offset += count
        }
        let instanceCount = self.instances.count
        let chunkLimit = max(1, min(1 << 20, Self.scratchElements / (instanceCount * self.maxEdges)))
        var chunkCapacity = max(1, min(chunkLimit, self.nodeCount))
        var scratch = self.makeBuffer(length: chunkCapacity * instanceCount * self.maxEdges * 4)
        var counts = self.makeBuffer(length: chunkCapacity * instanceCount * 4)
        var totals = self.makeBuffer(length: chunkCapacity * 4)
        var offsets = self.makeBuffer(length: (chunkCapacity + 1) * 4)
        let recommended = Int(min(UInt64(Int.max), self.device.recommendedMaxWorkingSetSize))
        let workingLimit = recommended - recommended / 4
        var capacity = StoreGPUCacheCapacity()
        var cachedCounts: MTLBuffer?
        var cachedTargets: MTLBuffer?
        var cachedSources = 0
        var cachedEdges = 0
        var firstCachedSource = 0
        var explored = 0

        func dump(
            firstSource: Int,
            sourceCount: Int,
            countPointer: UnsafeMutablePointer<UInt32>,
            targetPointer: UnsafeMutablePointer<UInt32>,
            reason: StoreGPUWriteReason,
            isolation: isolated (any Actor)? = #isolation
        ) async throws {
            await beginWrite(reason, sourceCount, self.nodeCount - explored, explored)
            var sourceOffset = 0
            var targetOffset = 0
            while sourceOffset < sourceCount {
                try Task.checkCancellation()
                var end = sourceOffset
                var edges = 0
                while end < sourceCount, end - sourceOffset < 4096,
                    end == sourceOffset || edges + Int(countPointer[end]) <= 32768
                {
                    edges += Int(countPointer[end])
                    end += 1
                }
                let keys = self.nodeKeys.contents().bindMemory(to: UInt64.self, capacity: self.nodeCount)
                let batch = StoreBatch(
                    sources: Array(
                        UnsafeBufferPointer(
                            start: keys + firstSource + sourceOffset,
                            count: end - sourceOffset
                        )
                    ),
                    counts: Array(
                        UnsafeBufferPointer(start: countPointer + sourceOffset, count: end - sourceOffset)
                    ),
                    targets: (0..<edges).map { keys[Int(targetPointer[targetOffset + $0])] },
                    pendingCount: self.nodeCount - explored,
                    processedCount: explored
                )
                try await sink(batch)
                sourceOffset = end
                targetOffset += edges
            }
            let pending = self.nodeCount - explored
            if reason != .final && pending > 0 {
                await resumeExploration(pending, explored)
            }
        }

        func flush(reason: StoreGPUWriteReason, isolation: isolated (any Actor)? = #isolation) async throws {
            guard cachedSources > 0, let counts = cachedCounts, let targets = cachedTargets else { return }
            try await dump(
                firstSource: firstCachedSource,
                sourceCount: cachedSources,
                countPointer: counts.contents().bindMemory(to: UInt32.self, capacity: cachedSources),
                targetPointer: targets.contents().bindMemory(to: UInt32.self, capacity: cachedEdges),
                reason: reason,
                isolation: isolation
            )
            cachedSources = 0
            cachedEdges = 0
            cachedCounts = nil
            cachedTargets = nil
            capacity = StoreGPUCacheCapacity()
        }

        func reserve(sources: Int, targets: Int) -> Bool {
            let allocated = self.device.currentAllocatedSize
            var available = max(0, workingLimit - allocated)
            if let outputCacheBudget {
                let retained = (capacity.sources + capacity.targets) * MemoryLayout<UInt32>.stride
                available = min(available, max(0, outputCacheBudget - retained))
            }
            guard
                let next = capacity.growing(
                    sources: sources,
                    targets: targets,
                    availableBytes: available,
                    maxBufferLength: self.device.maxBufferLength
                )
            else { return false }
            var newCounts = cachedCounts
            var newTargets = cachedTargets
            if next.sources != capacity.sources {
                guard
                    let buffer = self.device.makeBuffer(length: next.sources * 4, options: .storageModeShared)
                else {
                    return false
                }
                if let previous = cachedCounts {
                    memcpy(buffer.contents(), previous.contents(), cachedSources * 4)
                }
                newCounts = buffer
            }
            if next.targets != capacity.targets {
                guard
                    let buffer = self.device.makeBuffer(length: next.targets * 4, options: .storageModeShared)
                else {
                    return false
                }
                if let previous = cachedTargets {
                    memcpy(buffer.contents(), previous.contents(), cachedEdges * 4)
                }
                newTargets = buffer
            }
            cachedCounts = newCounts
            cachedTargets = newTargets
            capacity = next
            return true
        }
        var config = self.config
        var processed = 0
        let clock = ContinuousClock()
        // swiftlint:disable:next closure_body_length
        let exploreTime = try await clock.measure {
            while processed < self.nodeCount {
                try Task.checkCancellation()
                let chunk = min(chunkLimit, self.nodeCount - processed)
                self.statistics.steps += 1
                self.statistics.expandedNodes += chunk
                self.statistics.largestStep = max(self.statistics.largestStep, chunk)
                if chunk < 1024 { self.statistics.smallSteps += 1 }
                if chunk > chunkCapacity {
                    if self.device.currentAllocatedSize >= workingLimit {
                        try await flush(reason: .memoryPressure, isolation: isolation)
                    }
                    chunkCapacity = min(chunkLimit, max(chunk, chunkCapacity * 2))
                    scratch = self.makeBuffer(length: chunkCapacity * instanceCount * self.maxEdges * 4)
                    counts = self.makeBuffer(length: chunkCapacity * instanceCount * 4)
                    totals = self.makeBuffer(length: chunkCapacity * 4)
                    offsets = self.makeBuffer(length: (chunkCapacity + 1) * 4)
                }
                self.errors.contents().storeBytes(of: 0, as: UInt32.self)
                let onCPU = chunk < cpuFrontierLimit
                if onCPU {
                    self.statistics.cpuSteps += 1
                    let flags = kernels.count(
                        keys: Self.pointer(self.nodeKeys, UInt64.self) + processed,
                        count: chunk,
                        scratch: Self.pointer(scratch, UInt32.self),
                        counts: Self.pointer(counts, UInt32.self),
                        totals: Self.pointer(totals, UInt32.self)
                    )
                    self.errors.contents().storeBytes(of: flags, as: UInt32.self)
                } else {
                    var chunkParams = SIMD2<UInt32>(UInt32(processed), UInt32(chunk))
                    self.run { encoder in
                        encoder.setComputePipelineState(self.countPipeline)
                        encoder.setBytes(&config, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 0)
                        encoder.setBytes(
                            &chunkParams,
                            length: MemoryLayout<SIMD2<UInt32>>.stride,
                            index: 1
                        )
                        let buffers: [MTLBuffer] = [
                            self.shiftsBuffer, self.masksBuffer, self.nodeBaseBuffer, self.nodeEdgeStart,
                            self.nodeEdgeCount,
                            self.edgeTarget, self.edgeStatic, self.edgeConStart, self.edgeConCount,
                            self.conGlobal,
                            self.conValue, self.contribKind, self.contribValue, self.nodeKeys, scratch,
                            counts, totals, self.errors,
                        ]
                        for (index, buffer) in buffers.enumerated() {
                            encoder.setBuffer(buffer, offset: 0, index: index + 2)
                        }
                        self.dispatch(encoder, self.countPipeline, chunk)
                    }
                }
                guard self.errors.contents().load(as: UInt32.self) == 0 else {
                    throw StorageError.invalidInput(
                        message: "GPU detected invalid component edges or conflicting globals."
                    )
                }
                let total = totals.contents().bindMemory(to: UInt32.self, capacity: chunk)
                let offsetPointer = offsets.contents().bindMemory(to: UInt32.self, capacity: chunk + 1)
                var start = 0
                while start < chunk {
                    try Task.checkCancellation()
                    var end = start
                    var cumulative = 0
                    offsetPointer[0] = 0
                    while end < chunk, cumulative + Int(total[end]) <= Self.candidateCapacity {
                        cumulative += Int(total[end])
                        offsetPointer[end - start + 1] = UInt32(cumulative)
                        end += 1
                    }
                    guard end > start else {
                        throw StorageError.invalidInput(
                            message: "A source exceeds the GPU successor capacity."
                        )
                    }
                    if self.device.currentAllocatedSize >= workingLimit {
                        try await flush(reason: .memoryPressure, isolation: isolation)
                    }
                    self.ensureCapacity(additional: cumulative)
                    if onCPU, cumulative <= cpuCandidateLimit {
                        let candidates = Self.pointer(self.candKey, UInt64.self)
                        _ = kernels.generate(
                            sources: start..<end,
                            totals: total,
                            counts: Self.pointer(counts, UInt32.self),
                            scratch: Self.pointer(scratch, UInt32.self),
                            candidates: candidates
                        )
                        let nodeCount = self.counter.contents().load(as: UInt32.self)
                        var table = FrontierVisitedTable(
                            ids: Self.pointer(self.tableId, UInt32.self),
                            keys: Self.pointer(self.tableKey, UInt64.self),
                            mask: UInt32(self.tableCapacity - 1),
                            nodeKeys: Self.pointer(self.nodeKeys, UInt64.self),
                            nodeCount: nodeCount
                        )
                        FrontierKernels.deduplicate(
                            candidates: candidates,
                            count: cumulative,
                            destinations: Self.pointer(self.candDst, UInt32.self),
                            table: &table
                        )
                        self.counter.contents().storeBytes(of: table.nodeCount, as: UInt32.self)
                    } else {
                        var params = SIMD4<UInt32>(UInt32(start), UInt32(end - start), UInt32(cumulative), 0)
                        self.run { encoder in
                            encoder.setComputePipelineState(self.generatePipeline)
                            encoder.setBytes(&config, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 0)
                            encoder.setBytes(&params, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 1)
                            let buffers: [MTLBuffer] = [
                                self.shiftsBuffer, counts, scratch, offsets, self.candKey, self.candDst,
                                self.candProbe,
                            ]
                            for (index, buffer) in buffers.enumerated() {
                                encoder.setBuffer(buffer, offset: 0, index: index + 2)
                            }
                            self.dispatch(encoder, self.generatePipeline, cumulative)
                        }
                        self.deduplicate(count: cumulative)
                    }
                    let dst = self.candDst.contents().bindMemory(to: UInt32.self, capacity: cumulative)
                    explored = processed + end
                    if !reserve(sources: cachedSources + end - start, targets: cachedEdges + cumulative) {
                        try await flush(reason: .cacheLimit, isolation: isolation)
                    }
                    if reserve(sources: cachedSources + end - start, targets: cachedEdges + cumulative),
                        let cachedCounts, let cachedTargets
                    {
                        if cachedSources == 0 { firstCachedSource = processed + start }
                        memcpy(cachedCounts.contents() + cachedSources * 4, total + start, (end - start) * 4)
                        memcpy(cachedTargets.contents() + cachedEdges * 4, dst, cumulative * 4)
                        cachedSources += end - start
                        cachedEdges += cumulative
                    } else {
                        try await dump(
                            firstSource: processed + start,
                            sourceCount: end - start,
                            countPointer: total + start,
                            targetPointer: dst,
                            reason: .cacheLimit,
                            isolation: isolation
                        )
                    }
                    await progress(self.nodeCount - explored, explored)
                    start = end
                }
                processed += chunk
            }
        }
        FileHandle.standardOutput.write(Data("\n".utf8))
        ProgressOutput.log("Completely explored Kripke structures in \(exploreTime).")
        ProgressOutput.log("\(self.statistics)")
        let elapsedTime = try await clock.measure {
            try await flush(reason: .final, isolation: isolation)
        }
        ProgressOutput.log("Finished flushing buffers in \(elapsedTime).")
    }
}
// swiftlint:enable type_contents_order
#endif
// swiftlint:enable file_length type_body_length function_body_length
