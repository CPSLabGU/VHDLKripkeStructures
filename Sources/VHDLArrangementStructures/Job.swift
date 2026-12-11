import VHDLKripkeStructures
import VHDLMachines
import VHDLParsing

// swiftlint:disable type_name

/// The jobs that need to be processed when creating an arrangements Kripke structure.
@usableFromInline
final class Job: Equatable, Hashable, Codable, Sendable {

    /// The underlying node.
    @usableFromInline let node: CombinedNode

    /// The arrangement this job belongs to.
    @usableFromInline let arrangement: Arrangement

    /// The properties of the node scoped to the arrangement.
    @inlinable var properties: [VariableName: SignalLiteral] {
        self.node.properties(arrangement: self.arrangement)
    }

    /// The global variables in this job.
    @inlinable var globalProperties: [ArrangementVariableName: SignalLiteral] {
        let globals = self.arrangement.globalVariables
        return Dictionary(uniqueKeysWithValues: self.properties.filter { globals.contains($0.key) })
    }

    /// The current state of the node to process.
    @inlinable var currentState: VariableName {
        node.name
    }

    /// The next state of the node to process.
    @inlinable var nextState: VariableName {
        node.nextState
    }

    /// Whether to execute the node on entry.
    @inlinable var executeOnEntry: Bool {
        node.executeOnEntry
    }

    /// The type of the node.
    @inlinable var type: NodeType {
        node.type
    }

    /// Creates a job from a combined node and an arrangement.
    @inlinable
    init(
        node: CombinedNode,
        arrangement: Arrangement
    ) {
        self.node = node
        self.arrangement = arrangement
    }

    /// Equality operation.
    @inlinable
    static func == (lhs: Job, rhs: Job) -> Bool {
        lhs.node == rhs.node && lhs.arrangement == rhs.arrangement
    }

    /// Hashing function.
    @inlinable
    func hash(into hasher: inout Hasher) {
        hasher.combine(self.node)
        hasher.combine(self.arrangement)
    }

}

// swiftlint:enable type_name
