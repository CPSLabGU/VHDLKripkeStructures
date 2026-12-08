import Testing
@testable import VHDLArrangementStructures
import VHDLMachines
import VHDLParsing

/// Tests for new Arrangement extensions.
@Suite
struct ArrangementTests {
    /// Arrangement containing a machine and a nested arrangement.
    private var nestedArrangement: Arrangement {
        get throws {
            let timerMapping = try #require(
                MachineMapping(machine: .timer, with: [VariableMapping(source: .x, destination: .pulse)])
            )
            let nestedMapping = try #require(
                ArrangementMapping(
                    arrangement: .pingPongArrangement,
                    with: [VariableMapping(source: .x, destination: .extY)]
                )
            )
            return try #require(
                Arrangement(
                    mappings: [.timer(): timerMapping],
                    externalSignals: [],
                    signals: [LocalSignal(type: .stdLogic, name: .x)],
                    clocks: [.clk50],
                    arrangements: [.pingPong(): nestedMapping]
                )
            )
        }
    }

    /// test arrangement creation.
    @Test("External variable set contains variables local to the arrangement.")
    func canConstructArrangement() {
        let expected: Set<VariableName> = [.extY, .x]
        let actual = Arrangement.testArrangement.externalVariablesSet
        let difference = actual.symmetricDifference(expected)
        #expect(difference.isEmpty)
    }

    /// Test external mappings.
    @Test("External mappings contains correct mappings for instances.")
    func externalMappingsAreCorrect() throws {
        let actual = Arrangement.testArrangement.externalMappings
        #expect(actual.count == 2)
        let mapping = try #require(actual[.m0])
        #expect(mapping.count == 2)
        let yMapping = try #require(mapping[.extY])
        #expect(yMapping == .y)
        let pulseMapping = try #require(mapping[.x])
        #expect(pulseMapping == .timerPulse)
        let timerMapping = try #require(actual[.m1])
        #expect(timerMapping.count == 1)
        let xMapping = try #require(timerMapping[.x])
        #expect(xMapping == .pulse)
    }

    /// Test reverse mappings.
    @Test("Reverse mappings contains correct mappings for instances.")
    func reverseMappingsAreCorrect() throws {
        let actual = Arrangement.testArrangement.reverseExternalMappings
        #expect(actual.count == 2)
        let mapping = try #require(actual[.m0])
        #expect(mapping.count == 2)
        let yMapping = try #require(mapping[.y])
        #expect(yMapping == .extY)
        let pulseMapping = try #require(mapping[.timerPulse])
        #expect(pulseMapping == .x)
        let timerMapping = try #require(actual[.m1])
        #expect(timerMapping.count == 1)
        let xMapping = try #require(timerMapping[.pulse])
        #expect(xMapping == .x)
    }

    /// Global variables are the arrangement's signals.
    @Test("Global variables only contain the signals of the arrangement.")
    func globalVariablesAreCorrect() {
        #expect(Arrangement.testArrangement.globalVariables == [.x])
        #expect(Arrangement.testArrangement.externalVariablesSet.isSuperset(of: [.extY]))
        #expect(!Arrangement.testArrangement.globalVariables.contains(.extY))
    }

    /// Nested arrangements contribute to the external mappings.
    @Test("External mappings include nested arrangements.")
    func nestedExternalMappings() throws {
        let arrangement = try nestedArrangement
        #expect(arrangement.externalVariablesSet == [.x])
        #expect(arrangement.externalMappings == [.m0: [.x: .extY], .m1: [.x: .pulse]])
    }

    /// Nested arrangements contribute to the reverse mappings.
    @Test("Reverse external mappings include nested arrangements.")
    func nestedReverseMappings() throws {
        let arrangement = try nestedArrangement
        #expect(arrangement.reverseExternalMappings == [.m0: [.extY: .x], .m1: [.pulse: .x]])
    }

    /// Mappings that are not external variables are ignored.
    @Test("Mappings to clocks are not external mappings.")
    func nonExternalMappingsAreIgnored() throws {
        let mapping = try #require(
            MachineMapping(
                machine: .timer,
                with: [
                    VariableMapping(source: .x, destination: .pulse),
                    VariableMapping(source: .clk, destination: .clk),
                ]
            )
        )
        let arrangement = try #require(
            Arrangement(
                mappings: [.timer(): mapping],
                externalSignals: [],
                signals: [LocalSignal(type: .stdLogic, name: .x)],
                clocks: [.clk50]
            )
        )
        #expect(arrangement.externalMappings == [.m1: [.x: .pulse]])
        #expect(arrangement.reverseExternalMappings == [.m1: [.pulse: .x]])
    }

    /// Start state uses defaults.
    @Test("Start state uses the default values of the signals.")
    func startStateUsesDefaults() throws {
        #expect(Arrangement.testArrangement.startState == [.x: .bit(value: .low)])
        let flag = try #require(VariableName(rawValue: "flag"))
        let count = try #require(VariableName(rawValue: "count"))
        let mapping = try #require(
            MachineMapping(machine: .timer, with: [VariableMapping(source: .x, destination: .pulse)])
        )
        let arrangement = try #require(
            Arrangement(
                mappings: [.timer(): mapping],
                externalSignals: [],
                signals: [
                    LocalSignal(type: .stdLogic, name: .x, defaultValue: .literal(value: .bit(value: .high))),
                    LocalSignal(type: .boolean, name: flag),
                    LocalSignal(
                        type: .integer,
                        name: count,
                        defaultValue: .literal(value: .integer(value: 5))
                    ),
                ],
                clocks: [.clk50]
            )
        )
        #expect(
            arrangement.startState == [
                .x: .bit(value: .high), flag: .boolean(value: false), count: .integer(value: 5),
            ]
        )
    }

    /// All instances are sorted by name.
    @Test("All instances contains machines and arrangements sorted by name.")
    func allInstancesAreSorted() throws {
        #expect(Arrangement.testArrangement.allInstances == [.pingPong(), .timer()])
        #expect(try nestedArrangement.allInstances == [.pingPong(), .timer()])
        let timerMapping = try #require(
            MachineMapping(machine: .timer, with: [VariableMapping(source: .x, destination: .pulse)])
        )
        let nestedMapping = try #require(
            ArrangementMapping(
                arrangement: .pingPongArrangement,
                with: [VariableMapping(source: .x, destination: .extY)]
            )
        )
        let mixed = try #require(
            Arrangement(
                mappings: [.timer(name: .m0): timerMapping],
                externalSignals: [],
                signals: [LocalSignal(type: .stdLogic, name: .x)],
                clocks: [.clk50],
                arrangements: [.pingPong(name: .m2): nestedMapping]
            )
        )
        #expect(mixed.allInstances == [.timer(name: .m0), .pingPong(name: .m2)])
    }

    /// External signals of machine instances.
    @Test("Externals for a machine instance are the machine's external signals.")
    func machineExternals() {
        let externals = Arrangement.testArrangement.externals(instance: .pingPong())
        #expect(
            externals == [
                .y: PortSignal(type: .stdLogic, name: .y, mode: .output),
                .timerPulse: PortSignal(type: .stdLogic, name: .timerPulse, mode: .input),
            ]
        )
        let timerExternals = Arrangement.testArrangement.externals(instance: .timer())
        #expect(timerExternals == [.pulse: PortSignal(type: .stdLogic, name: .pulse, mode: .output)])
    }

    /// External signals of arrangement instances.
    @Test("Externals for a nested arrangement instance are the arrangement's external signals.")
    func arrangementExternals() throws {
        let externals = try nestedArrangement.externals(instance: .pingPong())
        #expect(externals == [.extY: PortSignal(type: .stdLogic, name: .extY, mode: .output)])
    }
}
