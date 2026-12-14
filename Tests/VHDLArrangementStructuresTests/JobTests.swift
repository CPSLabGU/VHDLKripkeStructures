import Foundation
import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLMachines
import VHDLParsing

/// Test suite for ``Job``.
@Suite
struct JobTests {

    /// The instances in the combined nodes.
    let instances: [MachineInstance] = [.pingPong(), .timer()]

    /// The combined read node.
    let readNode: CombinedNode

    /// The combined write node.
    let writeNode: CombinedNode

    /// The job under test.
    let job: Job

    /// Create the job under test.
    init() {
        self.readNode = CombinedNode(nodes: [.pingRead, .timerReadPulse], instances: instances)
        self.writeNode = CombinedNode(nodes: [.pingWrite, .timerWritePulse], instances: instances)
        self.job = Job(node: readNode, arrangement: .testArrangement)
    }

    /// Progress output uses grouped numbers and local timestamps.
    @Test("Progress output uses grouped numbers and local timestamps.")
    func testProgressOutputFormatting() {
        #expect(ProgressOutput.number(1_234_567) == "1,234,567")
        #expect(ProgressOutput.number(-1_234_567) == "-1,234,567")
        let date = Date(timeIntervalSince1970: 0)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        #expect(
            ProgressOutput.message("Ready", date: date) == "[\(formatter.string(from: date))] Ready"
        )
    }

    /// The initialiser sets the stored properties.
    @Test("Initialiser sets stored properties.")
    func testInitialiser() {
        #expect(job.node == readNode)
        #expect(job.arrangement == .testArrangement)
    }

    /// Properties are scoped to the arrangement.
    @Test("Properties are derived from the node within the arrangement.")
    func testProperties() {
        // swiftlint:disable force_unwrapping
        let expected: [VariableName: SignalLiteral] = [
            .extY: .bit(value: .low),
            .x: .bit(value: .high),
            VariableName(rawValue: "M0_executeOnEntry")!: .boolean(value: true),
            VariableName(rawValue: "M1_counter")!: .integer(value: 0),
            VariableName(rawValue: "M1_executeOnEntry")!: .boolean(value: false),
        ]
        // swiftlint:enable force_unwrapping
        #expect(job.properties == expected)
        let writeJob = Job(node: writeNode, arrangement: .testArrangement)
        #expect(writeJob.properties == writeNode.properties(arrangement: .testArrangement))
    }

    /// Only the global variables are included.
    @Test("Global properties only contain the arrangement's global signals.")
    func testGlobalProperties() {
        #expect(job.globalProperties == [.x: .bit(value: .high)])
    }

    /// The state and type properties are forwarded from the node.
    @Test("State, entry and type properties come from the node.")
    func testForwardedProperties() throws {
        let readState = try #require(VariableName(rawValue: "Ping__CountTime"))
        #expect(job.currentState == readState)
        #expect(job.nextState == readState)
        #expect(!job.executeOnEntry)
        #expect(job.type == .read)
        let writeJob = Job(node: writeNode, arrangement: .testArrangement)
        let writeNextState = try #require(VariableName(rawValue: "Pong__CountTime"))
        #expect(writeJob.currentState == readState)
        #expect(writeJob.nextState == writeNextState)
        #expect(!writeJob.executeOnEntry)
        #expect(writeJob.type == .write)
    }

    /// Equality depends on both the node and the arrangement.
    @Test("Equality compares the node and arrangement.")
    func testEquality() {
        #expect(job == Job(node: readNode, arrangement: .testArrangement))
        #expect(job != Job(node: writeNode, arrangement: .testArrangement))
        #expect(job != Job(node: readNode, arrangement: .pingPongQuickTimerArrangement))
    }

    /// Hashing is consistent with equality.
    @Test("Hashing is consistent with equality.")
    func testHashing() {
        let same = Job(node: readNode, arrangement: .testArrangement)
        let differentNode = Job(node: writeNode, arrangement: .testArrangement)
        let differentArrangement = Job(node: readNode, arrangement: .pingPongQuickTimerArrangement)
        #expect(job.hashValue == same.hashValue)
        let jobs: Set<Job> = [job, same, differentNode, differentArrangement]
        #expect(jobs.count == 3)
        #expect(jobs.contains(job))
    }

    /// Codable round trip.
    @Test("Job survives a Codable round trip.")
    func testCodable() throws {
        let data = try JSONEncoder().encode(job)
        let decoded = try JSONDecoder().decode(Job.self, from: data)
        #expect(decoded == job)
    }

}
