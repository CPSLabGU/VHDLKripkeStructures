import Testing
@testable import VHDLArrangementStructures
import VHDLKripkeStructures
import VHDLParsing

/// Test suite for `SignalType` extensions.
@Suite
struct SignalTypeTests {

    /// Test default values.
    @Test
    func testDefault() {
        #expect(SignalType.bit.default == .bit(value: .low))
        #expect(SignalType.stdLogic.default == .bit(value: .low))
        #expect(SignalType.stdULogic.default == .bit(value: .low))
        #expect(SignalType.boolean.default == .boolean(value: false))
        #expect(SignalType.natural.default == .integer(value: 0))
        #expect(SignalType.integer.default == .integer(value: 0))
        #expect(SignalType.positive.default == .integer(value: 1))
        #expect(SignalType.real.default == .decimal(value: 0.0))
    }

    // swiftlint:disable function_body_length

    /// Test ranged default values.
    @Test
    func testRangedDefault() {
        #expect(
            SignalType.ranged(
                type: .bitVector(
                    size: .downto(
                        upper: .literal(value: .integer(value: 3)),
                        lower: .literal(value: .integer(value: 0))
                    )
                )
            )
            .default == .vector(value: .bits(value: BitVector(values: [.low, .low, .low, .low])))
        )
        #expect(
            SignalType.ranged(
                type: .stdLogicVector(
                    size: .to(
                        lower: .literal(value: .integer(value: 2)),
                        upper: .literal(value: .integer(value: 4))
                    )
                )
            )
            .default == .vector(value: .bits(value: BitVector(values: [.low, .low, .low])))
        )
        #expect(
            SignalType.ranged(
                type: .stdULogicVector(
                    size: .downto(
                        upper: .literal(value: .integer(value: 2)),
                        lower: .literal(value: .integer(value: 0))
                    )
                )
            )
            .default == .vector(value: .bits(value: BitVector(values: [.low, .low, .low])))
        )
        #expect(
            SignalType.ranged(
                type: .unsigned(
                    size: .downto(
                        upper: .literal(value: .integer(value: 3)),
                        lower: .literal(value: .integer(value: 0))
                    )
                )
            )
            .default == .integer(value: 0)
        )
        #expect(
            SignalType.ranged(
                type: .signed(
                    size: .downto(
                        upper: .literal(value: .integer(value: 3)),
                        lower: .literal(value: .integer(value: 0))
                    )
                )
            )
            .default == .integer(value: 0)
        )
        #expect(
            SignalType.ranged(
                type: .integer(
                    size: .to(
                        lower: .literal(value: .integer(value: -2)),
                        upper: .literal(value: .integer(value: 3))
                    )
                )
            )
            .default == .integer(value: 0)
        )
        #expect(
            SignalType.ranged(
                type: .integer(
                    size: .to(
                        lower: .literal(value: .integer(value: 4)),
                        upper: .literal(value: .integer(value: 8))
                    )
                )
            )
            .default == .integer(value: 4)
        )
    }

    // swiftlint:enable function_body_length

    /// Test `Expression` expands into `SignalLiteral`.
    @Test
    func testLiteralExpansion() {
        #expect(Expression.literal(value: .integer(value: 123)).literal == .integer(value: 123))
    }

}
