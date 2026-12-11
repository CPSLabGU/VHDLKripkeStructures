import Foundation
import VHDLKripkeStructures
import VHDLMachines
import VHDLParsing

/// A collection of nodes that need to be processed when creating an Arrangements Kripke structure.
@usableFromInline
final class CombinedNode: Hashable, Codable, Sendable, Equatable, CustomStringConvertible {
    /// The nodes sharing the same instance of execution.
    @usableFromInline let nodes: [Node]

    /// The instances associated with these nodes.
    @usableFromInline let instances: [LLFSMInstance]

    /// The name of the instance associated with these nodes.
    @inlinable var instanceNames: [MachineInstanceName] {
        self.instances.map(\.name)
    }

    /// The type of the combined node.
    @usableFromInline let type: NodeType

    /// The debug description of the combined node.
    @inlinable var description: String {
        self.nodes.indices.map { "\(self.instanceNames[$0].rawValue): \(self.nodes[$0].description)" }
            .joined(separator: "\n")
    }

    /// Whether all nodes in the combined node execute onEntry.
    @inlinable var executeOnEntry: Bool {
        nodes.allSatisfy(\.executeOnEntry)
    }

    /// The name of the combined node.
    @inlinable var name: VariableName {
        let underscores = 2 * (self.instances.count - 1)
        let availableCharacters = 255 - underscores
        let charactersPerInstance = availableCharacters / instances.count
        guard charactersPerInstance > 0 else {
            fatalError("Cannot construct name for the combined node due to character limit.")
        }
        let rawName = zip(instanceNames, nodes)
            .sorted { $0.0 < $1.0 }
            .map {
                "\($0.1.currentState.rawValue)".prefix(charactersPerInstance)
            }
            .joined(separator: "__")
        guard let name = VariableName(rawValue: rawName) else {
            fatalError("Cannot construct name of state from \(rawName)")
        }
        return name
    }

    /// The name of the next state.
    @inlinable var nextState: VariableName {
        let underscores = 2 * (self.instances.count - 1)
        let availableCharacters = 255 - underscores
        let charactersPerInstance = availableCharacters / instances.count
        guard charactersPerInstance > 0 else {
            fatalError("Cannot construct name for the combined node due to character limit.")
        }
        let rawName = zip(instanceNames, nodes)
            .sorted { $0.0 < $1.0 }
            .map {
                "\($0.1.nextState.rawValue)".prefix(charactersPerInstance)
            }
            .joined(separator: "__")
        guard let name = VariableName(rawValue: rawName) else {
            fatalError("Cannot construct name of state from \(rawName)")
        }
        return name
    }

    /// Initialise the combined node.
    convenience init(nodes: [Node], instances: [LLFSMInstance]) {
        guard nodes.count == instances.count else {
            fatalError("The number of nodes must match the number of instances.")
        }
        let scopedNodes = zip(instances, nodes).map { ScopedNode(instance: $0, node: $1) }
        self.init(scopedNodes: scopedNodes)
    }

    /// Conversion init.
    convenience init(scopedNodes: [ScopedNode]) {
        let sortedNodes = scopedNodes.sorted()
        self.init(nodesSorted: sortedNodes.map { $0.node }, instancesSorted: sortedNodes.map { $0.instance })
    }

    /// Initialise the stored properties.
    private init(nodesSorted: [Node], instancesSorted: [LLFSMInstance]) {
        guard !nodesSorted.isEmpty, nodesSorted.count == instancesSorted.count,
            nodesSorted.allSatisfy({ $0.type == nodesSorted[0].type }),
            Set(instancesSorted.map(\.name)).count == instancesSorted.count
        else {
            fatalError(
                "The nodes are invalid. The number of nodes must match the number of instance names "
                    + "and must all have the same type."
            )
        }
        self.nodes = nodesSorted
        self.instances = instancesSorted
        self.type = nodesSorted[0].type
    }

    /// Equality conformance.
    @inlinable
    static func == (lhs: CombinedNode, rhs: CombinedNode) -> Bool {
        lhs.nodes == rhs.nodes && lhs.instances == rhs.instances
    }

    /// Hashing function.
    @inlinable
    func hash(into hasher: inout Hasher) {
        hasher.combine(nodes)
        hasher.combine(instances)
    }

    /// Calculate properties for the combined node that exists in the given arrangement.
    @inlinable
    func properties(arrangement: Arrangement) -> [VariableName: SignalLiteral] {
        let excludeDictionary = Dictionary(
            uniqueKeysWithValues: arrangement.reverseExternalMappings.map { ($0.key, Set($0.value.keys)) }
        )
        let scopedProperties = self.properties(excluding: excludeDictionary)
        let mappings = arrangement.externalMappings
        // swiftlint:disable:next closure_body_length
        let additionalPropertiesRaw = arrangement.externalVariablesSet.compactMap { external in
            var properties: [SignalLiteral] = []
            for index in self.nodes.indices {
                let node = self.nodes[index]
                let instance = self.instances[index]
                let signals = arrangement.externals(instance: instance)
                guard let mapping = mappings[instance.name],
                    let localName = mapping[external],
                    let property = node.properties[localName],
                    let signal = signals[localName]
                else {
                    continue
                }
                switch node.type {
                case .read:
                    if signal.mode == .output {
                        properties.append(property)
                        continue
                    }
                case .write:
                    if signal.mode == .input {
                        properties.append(property)
                        continue
                    }
                }
                return (external, property)
            }
            guard properties.isEmpty else {
                guard Set(properties).count == 1 else {
                    fatalError("Conflicting properties for external \(external): \(properties)")
                }
                return (external, properties[0])
            }
            // print(
            //     "Failed to find any Machine that uses arrangement definition \(external). "
            //         + "Thus, pruning references to \(external) from the graph."
            // )
            return nil
        }
        let additionalProperties = Dictionary(uniqueKeysWithValues: additionalPropertiesRaw)
        return scopedProperties.merging(additionalProperties) { _, _ in
            fatalError("duplicate keys!")
        }
    }

    /// Derive the scoped properties for the combined node.
    @inlinable
    func properties(excluding: [MachineInstanceName: Set<VariableName>] = [:]) -> [VariableName:
        SignalLiteral]
    {
        let nodes = zip(self.instanceNames, self.nodes)
        var properties: [VariableName: SignalLiteral] = [:]
        for (instanceName, node) in nodes {
            let excludeList = excluding[instanceName] ?? []
            for (propertyName, propertyValue) in node.properties where !excludeList.contains(propertyName) {
                // swiftlint:disable:next force_unwrapping
                let newName = VariableName(rawValue: "\(instanceName.rawValue)_\(propertyName.rawValue)")!
                properties[newName] = propertyValue
            }
            // swiftlint:disable:next force_unwrapping
            properties[VariableName(rawValue: "\(instanceName.rawValue)_executeOnEntry")!] = .boolean(
                value: node.executeOnEntry
            )
        }
        return properties
    }
}
