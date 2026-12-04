import Foundation

/// A JSON-shaped value tree that both implementations' observations are reduced to
/// before they are compared.
///
/// Comparing `Encodable` output through this tree, rather than through `Equatable`,
/// is deliberate: the legacy and candidate implementations usually do not share a
/// Swift type (an Objective-C model vs. a `Codable` struct), and the comparison has to
/// be path-addressable so normalisation rules and divergence fingerprints can name
/// *where* two outputs differ without carrying *what* the values were.
///
/// Integers are kept apart from floating-point numbers so that 64-bit identifiers
/// do not silently round through `Double` and compare equal when they are not.
public enum CanonicalValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([CanonicalValue])
    case object([String: CanonicalValue])

    /// Encodes `value` with `JSONEncoder` and reads it back as a canonical tree.
    ///
    /// Throws whatever `JSONEncoder` throws (for example on a non-finite `Double`).
    public init<T: Encodable>(encoding value: T) throws {
        let data = try JSONEncoder().encode(value)
        self = try JSONDecoder().decode(CanonicalValue.self, from: data)
    }

    /// Parses JSON bytes into a canonical tree.
    public init(json data: Data) throws {
        self = try JSONDecoder().decode(CanonicalValue.self, from: data)
    }

    /// A short name for the case, used in type-mismatch reporting.
    public var typeName: String {
        switch self {
        case .null: return "null"
        case .bool: return "bool"
        case .integer: return "integer"
        case .number: return "number"
        case .string: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }

    /// A deterministic serialisation: object keys are sorted, strings are escaped so the
    /// mapping is injective. Used to sort unordered arrays and as hashing input.
    /// Subtrees deeper than `canonicalDepthLimit` are written as `<deep>`, so the
    /// recursion is bounded even for hand-built trees (two trees that differ only
    /// below that depth serialise the same).
    public var canonicalString: String {
        var out = ""
        Self.write(self, depth: 0, into: &out)
        return out
    }

    public static let canonicalDepthLimit = 128

    private static func write(_ value: CanonicalValue, depth: Int, into out: inout String) {
        if depth > canonicalDepthLimit {
            out += "<deep>"
            return
        }
        switch value {
        case .null:
            out += "null"
        case .bool(let b):
            out += b ? "true" : "false"
        case .integer(let i):
            out += String(i)
        case .number(let d):
            // `description` is deterministic for a given Double; the "d" prefix keeps
            // `.number(2)` and `.integer(2)` distinct in the serialisation.
            out += "d" + d.description
        case .string(let s):
            out += "\""
            out += escape(s)
            out += "\""
        case .array(let items):
            out += "["
            for (offset, item) in items.enumerated() {
                if offset > 0 { out += "," }
                write(item, depth: depth + 1, into: &out)
            }
            out += "]"
        case .object(let members):
            out += "{"
            for (offset, key) in members.keys.sorted().enumerated() {
                if offset > 0 { out += "," }
                out += "\"" + escape(key) + "\":"
                if let member = members[key] {
                    write(member, depth: depth + 1, into: &out)
                }
            }
            out += "}"
        }
    }

    private static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }
}

extension CanonicalValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .integer(i)
        } else if let d = try? container.decode(Double.self) {
            self = .number(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let a = try? container.decode([CanonicalValue].self) {
            self = .array(a)
        } else if let o = try? container.decode([String: CanonicalValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .integer(let i): try container.encode(i)
        case .number(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }
}
