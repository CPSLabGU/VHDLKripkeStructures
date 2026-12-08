import VHDLKripkeStructures
import VHDLParsing

/// Add test nodes.
extension Node {

    /// The pingPong read Node with pulse.
    static let pingRead = Node(
        type: .read,
        currentState: .ping,
        executeOnEntry: true,
        nextState: .ping,
        properties: [.y: .bit(value: .low), .timerPulse: .bit(value: .high)]
    )

    /// The pingPong read Node with pulse.
    static let pingReadNoPulse = Node(
        type: .read,
        currentState: .ping,
        executeOnEntry: true,
        nextState: .ping,
        properties: [.y: .bit(value: .low), .timerPulse: .bit(value: .low)]
    )

    /// The pingPong write Node with pulse.
    static let pingWrite = Node(
        type: .write,
        currentState: .ping,
        executeOnEntry: true,
        nextState: .pong,
        properties: [.y: .bit(value: .high), .timerPulse: .bit(value: .high)]
    )

    /// The pingPong write Node with pulse.
    static let pingWriteNoPulse = Node(
        type: .write,
        currentState: .ping,
        executeOnEntry: true,
        nextState: .pong,
        properties: [.y: .bit(value: .high), .timerPulse: .bit(value: .low)]
    )

    /// Timer read node without pulse.
    static let timerRead = Node(
        type: .read,
        currentState: .countTime,
        executeOnEntry: false,
        nextState: .countTime,
        properties: [.pulse: .bit(value: .low), .counter: .integer(value: 27)]
    )

    /// Timer write node without pulse.
    static let timerWrite = Node(
        type: .write,
        currentState: .countTime,
        executeOnEntry: false,
        nextState: .countTime,
        properties: [.pulse: .bit(value: .low), .counter: .integer(value: 28)]
    )

    /// Timer read node with pulse.
    static let timerReadPulse = Node(
        type: .read,
        currentState: .countTime,
        executeOnEntry: false,
        nextState: .countTime,
        properties: [.pulse: .bit(value: .high), .counter: .integer(value: 0)]
    )

    /// Timer write node with pulse.
    static let timerWritePulse = Node(
        type: .write,
        currentState: .countTime,
        executeOnEntry: false,
        nextState: .countTime,
        properties: [.pulse: .bit(value: .low), .counter: .integer(value: 1)]
    )

    /// Timer write node with pulse.
    static let timerWriteSetPulse = Node(
        type: .write,
        currentState: .countTime,
        executeOnEntry: false,
        nextState: .countTime,
        properties: [.pulse: .bit(value: .high), .counter: .integer(value: 100)]
    )

}
