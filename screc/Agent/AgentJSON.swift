import Foundation

/// A JSON value. The agent interface uses this instead of the MCP SDK's type,
/// so that everything but `AgentServer` works, and is tested, without the SDK.
enum AgentJSON: Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([AgentJSON])
    case object([String: AgentJSON])

    subscript(key: String) -> AgentJSON? {
        if case .object(let fields) = self { fields[key] } else { nil }
    }

    var string: String? { if case .string(let value) = self { value } else { nil } }
    var array: [AgentJSON]? { if case .array(let value) = self { value } else { nil } }
    var object: [String: AgentJSON]? { if case .object(let value) = self { value } else { nil } }
    var bool: Bool? { if case .bool(let value) = self { value } else { nil } }

    var number: Double? {
        switch self {
        case .int(let value): Double(value)
        case .double(let value): value
        default: nil
        }
    }

    /// Also 10.0, which is an integer to JSON Schema.
    var int: Int? {
        switch self {
        case .int(let value): value
        case .double(let value): Int(exactly: value)
        default: nil
        }
    }

    /// Keys in a fixed order, so equal values give equal text.
    var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    /// For literals in the source.
    init(parsing text: String) throws {
        self = try JSONDecoder().decode(AgentJSON.self, from: Data(text.utf8))
    }

    /// An object without the fields that are nil.
    static func fields(_ fields: [String: AgentJSON?]) -> AgentJSON {
        .object(fields.compactMapValues { $0 })
    }

    static func optional(_ value: Int?) -> AgentJSON { value.map { .int($0) } ?? .null }
    static func optional(_ value: String?) -> AgentJSON { value.map { .string($0) } ?? .null }

    /// Seconds and the like: more digits than anyone needs only cost tokens.
    static func rounded(_ value: Double, digits: Int = 1) -> AgentJSON {
        guard value.isFinite else { return .null }
        let factor = pow(10, Double(digits))
        return .double((value * factor).rounded() / factor)
    }
}

extension AgentJSON: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([AgentJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: AgentJSON].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension AgentJSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral {
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(arrayLiteral elements: AgentJSON...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, AgentJSON)...) {
        self = .object(Dictionary(elements) { _, last in last })
    }
}
