/// One concrete step into a `CanonicalValue`: an object key or an array index.
public enum PathStep: Sendable, Hashable, CustomStringConvertible {
    case key(String)
    case index(Int)

    public var description: String {
        switch self {
        case .key(let k): return k
        case .index(let i): return "[\(i)]"
        }
    }
}

/// A pattern over concrete paths, used by normalisation rules.
///
/// `"*"` in an array literal is a wildcard that matches any array index or any object
/// key at that depth. Build a path with `FieldPath(components:)` if you need a literal
/// key named `*`.
public struct FieldPath: Sendable, Hashable, ExpressibleByArrayLiteral, CustomStringConvertible {
    public enum Component: Sendable, Hashable {
        case key(String)
        case wildcard
    }

    public let components: [Component]

    public init(components: [Component]) {
        self.components = components
    }

    public init(arrayLiteral elements: String...) {
        self.components = elements.map { $0 == "*" ? .wildcard : .key($0) }
    }

    /// True when `path` has the same depth and every step matches.
    public func matches(_ path: [PathStep]) -> Bool {
        guard path.count == components.count else { return false }
        for (component, step) in zip(components, path) {
            switch (component, step) {
            case (.wildcard, _):
                continue
            case (.key(let expected), .key(let actual)):
                if expected != actual { return false }
            case (.key, .index):
                return false
            }
        }
        return true
    }

    public var description: String {
        components.map { component -> String in
            switch component {
            case .key(let k): return k
            case .wildcard: return "*"
            }
        }.joined(separator: ".")
    }
}
