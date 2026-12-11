import Foundation
import VHDLKripkeStructures
import VHDLParsing

/// Persistent lookup keys independent of Swift's randomized Hasher and dictionary order.
extension SQLiteStore {
    /// Encode normalized fields into an unambiguous, ordered key.
    static func key(_ node: Node, encoder: JSONEncoder) throws -> Data {
        var fields = [
            node.type == .read ? "read" : "write",
            node.currentState.rawValue.lowercased(),
            node.executeOnEntry ? "true" : "false",
            node.nextState.rawValue.lowercased(),
        ]
        let properties = node.properties.map { (name: $0.key.rawValue.lowercased(), literal: $0.value) }
            .sorted { $0.name < $1.name }
        for (name, literal) in properties {
            fields.append(name)
            fields.append(Self.literalKey(literal))
        }
        return try encoder.encode(fields)
    }

    /// A 64-bit FNV-1a digest of the normalized key; collisions are resolved by full value equality.
    static func hash(_ node: Node, encoder: JSONEncoder) throws -> Int64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in try Self.key(node, encoder: encoder) {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return Int64(bitPattern: hash)
    }

    /// The identity hash using the store's encoder.
    func hash(_ node: Node) throws -> Int64 {
        try Self.hash(node, encoder: self.encoder)
    }

    /// Scalar and simple vector keys; indexed expressions are confirmed by full value equality.
    private static func literalKey(_ literal: SignalLiteral) -> String {
        switch literal {
        case .bit(let value):
            return "bit:" + value.rawValue
        case .boolean(let value):
            return value ? "boolean:true" : "boolean:false"
        case .decimal(let value):
            return "decimal:" + (value == 0 ? "0" : String(value))
        case .integer(let value):
            return "integer:" + String(value)
        case .logic(let value):
            return "logic:" + value.rawValue
        case .vector(let value):
            switch value {
            case .bits:
                return "bits:" + value.rawValue.lowercased()
            case .logics:
                return "logics:" + value.rawValue.lowercased()
            case .hexademical:
                return "hex:" + value.rawValue.lowercased()
            case .octal:
                return "octal:" + value.rawValue.lowercased()
            case .indexed:
                return "indexed"
            }
        }
    }
}
