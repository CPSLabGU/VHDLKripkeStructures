import VHDLKripkeStructures
import VHDLKripkeStructureStorage
import VHDLMachines
import VHDLParsing

/// Builds combined nodes from cached per-component pieces, matching `Node(node:arrangement:)` exactly.
struct CombinedNodeBuilder: Sendable {
    /// Validated combined state names, owned by one worker.
    typealias NameCache = [String: VariableName]

    /// How a component node determines an external variable.
    enum Contribution: Sendable {
        /// The node does not map the external.
        case none
        /// The node's value wins over all later instances.
        case dominant(SignalLiteral)
        /// The node's value must agree with other special contributions.
        case special(SignalLiteral)
    }

    /// The arrangement-independent pieces of one component node.
    struct Part: Sendable {
        /// The node's type, which must agree across a combined node.
        let type: NodeType
        /// Whether the node executes on entry.
        let executeOnEntry: Bool
        /// The truncated current-state name.
        let current: String
        /// The truncated next-state name.
        let next: String
        /// Renamed scoped properties in assignment order.
        let scoped: [(name: VariableName, value: SignalLiteral)]
        /// The node's contribution to each external, indexed like ``CombinedNodeBuilder/externals``.
        let contributions: [Contribution]
    }

    /// The instances in combined-node order.
    let instances: [LLFSMInstance]
    /// The external variables resolved for every combined node.
    let externals: [VariableName]
    /// The longest state-name prefix each instance contributes.
    private let prefixLength: Int
    /// Properties mapped to externals, excluded from each instance's scoped properties.
    private let excluded: [Set<VariableName>]
    /// The local name of each external in each instance.
    private let mappings: [[VariableName: VariableName]]
    /// The external signal definitions of each instance.
    private let signals: [[VariableName: PortSignal]]

    /// Compute arrangement lookups once; `instances` must already be sorted by name.
    init(arrangement: Arrangement, instances: [LLFSMInstance]) throws {
        guard !instances.isEmpty else {
            throw StorageError.invalidInput(message: "A combined node requires at least one instance.")
        }
        let prefixLength = (255 - 2 * (instances.count - 1)) / instances.count
        guard prefixLength > 0 else {
            throw StorageError.invalidInput(message: "Combined state names exceed the character limit.")
        }
        let reverse = arrangement.reverseExternalMappings
        let forward = arrangement.externalMappings
        self.instances = instances
        self.externals = Array(arrangement.externalVariablesSet)
        self.prefixLength = prefixLength
        self.excluded = instances.map { reverse[$0.name].map { Set($0.keys) } ?? [] }
        self.mappings = instances.map { forward[$0.name] ?? [:] }
        self.signals = instances.map { arrangement.externals(instance: $0) }
    }

    /// Join state prefixes, validating each distinct name once per cache.
    private static func name(_ prefixes: [String], cache: inout NameCache) throws -> VariableName {
        let raw = prefixes.joined(separator: "__")
        if let name = cache[raw] { return name }
        guard let name = VariableName(rawValue: raw) else {
            throw StorageError.invalidInput(message: "Cannot construct name of state from \(raw).")
        }
        cache[raw] = name
        return name
    }

    /// Precompute a component node's pieces for the instance at `index`.
    func part(_ node: Node, instance index: Int) throws -> Part {
        let instanceName = self.instances[index].name.rawValue
        func renamed(_ name: String) throws -> VariableName {
            guard let name = VariableName(rawValue: "\(instanceName)_\(name)") else {
                throw StorageError.invalidInput(message: "Cannot scope property \(name) to \(instanceName).")
            }
            return name
        }
        var scoped = try node.properties
            .filter { !self.excluded[index].contains($0.key) }
            .map { (name: try renamed($0.key.rawValue), value: $0.value) }
        scoped.append((name: try renamed("executeOnEntry"), value: .boolean(value: node.executeOnEntry)))
        let contributions = self.externals.map { external -> Contribution in
            guard let local = self.mappings[index][external], let value = node.properties[local],
                let signal = self.signals[index][local]
            else {
                return .none
            }
            switch (node.type, signal.mode) {
            case (.read, .output), (.write, .input):
                return .special(value)
            default:
                return .dominant(value)
            }
        }
        return Part(
            type: node.type,
            executeOnEntry: node.executeOnEntry,
            current: String(node.currentState.rawValue.prefix(self.prefixLength)),
            next: String(node.nextState.rawValue.prefix(self.prefixLength)),
            scoped: scoped,
            contributions: contributions
        )
    }

    /// Combine parts given in instance order into the equivalent arrangement node.
    @inlinable
    func build(_ parts: [Part], names: inout NameCache) throws -> Node {
        guard parts.count == self.instances.count, let type = parts.first?.type,
            parts.allSatisfy({ $0.type == type })
        else {
            throw StorageError.invalidInput(message: "Combined node parts must share one node type.")
        }
        var properties: [VariableName: SignalLiteral] = [:]
        for part in parts {
            for property in part.scoped { properties[property.name] = property.value }
        }
        for (index, external) in self.externals.enumerated() {
            guard let value = try self.resolve(external: index, parts: parts) else { continue }
            guard properties.updateValue(value, forKey: external) == nil else {
                throw StorageError.invalidInput(message: "External \(external) duplicates a scoped property.")
            }
        }
        return Node(
            type: type,
            currentState: try Self.name(parts.map(\.current), cache: &names),
            executeOnEntry: parts.allSatisfy(\.executeOnEntry),
            nextState: try Self.name(parts.map(\.next), cache: &names),
            properties: properties
        )
    }

    /// The first dominant value, otherwise the agreed special value.
    private func resolve(external index: Int, parts: [Part]) throws -> SignalLiteral? {
        var special: SignalLiteral?
        for part in parts {
            switch part.contributions[index] {
            case .none:
                continue
            case .dominant(let value):
                return value
            case .special(let value):
                guard let existing = special else {
                    special = value
                    continue
                }
                guard existing == value else {
                    throw StorageError.invalidInput(
                        message: "Conflicting properties for external \(self.externals[index])."
                    )
                }
            }
        }
        return special
    }
}
