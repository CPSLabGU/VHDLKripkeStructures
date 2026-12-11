import VHDLMachines
import VHDLParsing

/// Add helper functions to Arrangement.
extension Arrangement {
    /// The set of external variable names.
    @inlinable var externalVariablesSet: Set<ArrangementVariableName> {
        Set(self.externalSignals.map(\.name) + self.signals.map(\.name))
    }

    /// The set of global variables.
    @inlinable var globalVariables: Set<ArrangementVariableName> {
        Set(self.signals.map(\.name))
    }

    /// The renamed external variables in each machine.
    @inlinable var externalMappings: [MachineInstanceName: [ArrangementVariableName: MachineVariableName]] {
        let machines = self.machines.map {
            let mappings = $0.value.mappings.filter { externalVariablesSet.contains($0.source) }
            let mappingsDictionary = Dictionary(
                uniqueKeysWithValues: (mappings.map { ($0.source, $0.destination) })
            )
            return ($0.key.name, mappingsDictionary)
        }
        let arrangements = self.arrangements.map {
            let mappings = $0.value.mappings.filter { externalVariablesSet.contains($0.source) }
            let mappingsDictionary = Dictionary(
                uniqueKeysWithValues: (mappings.map { ($0.source, $0.destination) })
            )
            return ($0.key.name, mappingsDictionary)
        }
        return Dictionary(uniqueKeysWithValues: machines + arrangements)
    }

    /// The reverse relationship of `externalMappings`.
    @inlinable var reverseExternalMappings:
        [MachineInstanceName: [MachineVariableName: ArrangementVariableName]]
    {
        let machines = self.machines.map {
            let mappings = $0.value.mappings.filter { externalVariablesSet.contains($0.source) }
            let reverseMappings = Dictionary(
                uniqueKeysWithValues: (mappings.map { ($0.destination, $0.source) })
            )
            return ($0.key.name, reverseMappings)
        }
        let arrangements = self.arrangements.map {
            let mappings = $0.value.mappings.filter { externalVariablesSet.contains($0.source) }
            let reverseMappings = Dictionary(
                uniqueKeysWithValues: (mappings.map { ($0.destination, $0.source) })
            )
            return ($0.key.name, reverseMappings)
        }
        return Dictionary(uniqueKeysWithValues: machines + arrangements)
    }

    /// The starting state of the global variables.
    @inlinable var startState: [ArrangementVariableName: SignalLiteral] {
        let globals = self.signals.map {
            ($0.name, $0.defaultValue?.literal ?? $0.type.signal.default)
        }
        return Dictionary(uniqueKeysWithValues: globals)
    }

    /// All instances including machines and sub-arrangements.
    @inlinable var allInstances: [LLFSMInstance] {
        let machineInstances = Array(self.machines.keys)
        let arrangementInstances = Array(self.arrangements.keys)
        guard Set(machineInstances.map(\.name)).isDisjoint(with: arrangementInstances.map(\.name)) else {
            fatalError("Duplicate instance names found between machines and arrangements")
        }
        return (machineInstances + arrangementInstances).sorted { $0.name < $1.name }
    }

    /// Fetch the external variable definitions for an instance.
    @inlinable
    func externals(instance: LLFSMInstance) -> [MachineVariableName: PortSignal] {
        guard let machineMapping = self.machines[instance] else {
            guard let arrangementMapping = self.arrangements[instance] else {
                fatalError("Instance \(instance.name) not found in arrangement")
            }
            return Dictionary(
                uniqueKeysWithValues: arrangementMapping.arrangement.externalSignals.map { ($0.name, $0) }
            )
        }
        return Dictionary(uniqueKeysWithValues: machineMapping.machine.externalSignals.map { ($0.name, $0) })
    }
}
