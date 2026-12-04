import Foundation
import ShadowCutover

// The demo's feature: turning an order payload from the server into the summary the
// checkout screen shows, and caching it. The legacy path is a hand-rolled
// `JSONSerialization` parser of the kind an Objective-C-era app accumulates. The
// candidate stands in for the `Codable` rewrite a coding agent would produce: it is
// hand-written for this demo, and its revisions v1–v3 carry the kinds of bugs that pass
// a skim review and a happy-path unit test.

/// The raw bytes from the server. `Codable` so regression cases can store it.
struct OrderPayload: Sendable, Codable, Hashable {
    let data: Data
}

/// What both parsers return. `receiptID` is minted per parse and `parsedAt` is the
/// wall clock: the normalisation rules exist for exactly these two fields.
struct OrderSummary: Sendable, Codable, Hashable {
    let orderID: String
    let customerName: String
    let lineCount: Int
    let totalMinor: Int64
    let currency: String
    let tags: [String]
    let receiptID: String
    let parsedAt: Double
}

/// The cache entry both parsers write to `orders/<id>`.
struct CachedOrder: Codable, Hashable {
    let totalMinor: Int64
    let lineCount: Int
    let currency: String
}

enum OrderParseError: Error, Equatable {
    case malformed
    case totalOutOfRange
    case unknownCurrency
}

/// Converts a Double total to minor units, refusing NaN, infinity and anything
/// `Int64` cannot hold (`Int64(Double)` traps on all three).
func minorUnits(_ total: Double) throws -> Int64 {
    // 2^63 is exactly representable as a Double; anything >= it does not fit.
    guard total.isFinite, total < 9_223_372_036_854_775_808.0, total >= -9_223_372_036_854_775_808.0 else {
        throw OrderParseError.totalOutOfRange
    }
    return Int64(total)
}

/// Reads an exchange rate through the effect port, so the shadow side replays the
/// exact rate the serving side saw.
func exchangeRate(_ currency: String, effects: any EffectPort) async throws -> Double? {
    guard let data = try await effects.read("fx/\(currency)"),
          let text = String(data: data, encoding: .utf8),
          let rate = Double(text), rate.isFinite
    else { return nil }
    return rate
}

func cacheEntry(_ summary: OrderSummary) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(CachedOrder(totalMinor: summary.totalMinor, lineCount: summary.lineCount, currency: summary.currency))
}

/// The legacy path. Its quirks are the specification: lines with quantity 0 still
/// count, halves round away from zero, and an unknown currency is priced at par.
enum LegacyOrderParser {
    static func parse(_ payload: OrderPayload, effects: any EffectPort) async throws -> OrderSummary {
        guard
            let root = try? JSONSerialization.jsonObject(with: payload.data) as? [String: Any],
            let id = root["id"] as? String,
            let customer = root["customer"] as? String,
            let currency = root["currency"] as? String,
            let lines = root["lines"] as? [[String: Any]]
        else { throw OrderParseError.malformed }
        let tags = root["tags"] as? [String] ?? []

        var subtotal = 0.0
        for line in lines {
            let quantity = (line["qty"] as? NSNumber)?.doubleValue ?? 0
            let price = (line["priceMinor"] as? NSNumber)?.doubleValue ?? 0
            subtotal += quantity * price
        }
        let rate = try await exchangeRate(currency, effects: effects) ?? 1.0
        let total = try minorUnits((subtotal * rate).rounded(.toNearestOrAwayFromZero))

        let summary = OrderSummary(
            orderID: id,
            customerName: customer,
            lineCount: lines.count,
            totalMinor: total,
            currency: currency,
            tags: tags,
            receiptID: UUID().uuidString,
            parsedAt: Date().timeIntervalSince1970
        )
        try await effects.write("orders/\(id)", try cacheEntry(summary))
        return summary
    }
}

/// The simulated agent rewrite (hand-written for the demo), by revision.
enum CandidateRevision: String, CaseIterable, Sendable {
    /// Drops zero-quantity lines from `lineCount` and rounds halves to even.
    case v1
    /// Fixes both v1 bugs. Still throws on a currency with no rate (legacy prices it at par).
    case v2
    /// Fixes the unknown-currency behaviour. Matches legacy.
    case v3

    var summary: String {
        switch self {
        case .v1: return "Drops qty-0 lines and rounds halves to even."
        case .v2: return "Fixes both v1 bugs, but throws on an unknown currency."
        case .v3: return "Prices an unknown currency at par, like legacy."
        }
    }

    var next: CandidateRevision? {
        switch self {
        case .v1: return .v2
        case .v2: return .v3
        case .v3: return nil
        }
    }
}

enum CandidateOrderParser {
    private struct WireLine: Decodable {
        let qty: Int
        let priceMinor: Int
    }

    private struct WireOrder: Decodable {
        let id: String
        let customer: String
        let currency: String
        let lines: [WireLine]
        let tags: [String]?
    }

    static func parse(_ payload: OrderPayload, revision: CandidateRevision, effects: any EffectPort) async throws -> OrderSummary {
        let wire: WireOrder
        do {
            wire = try JSONDecoder().decode(WireOrder.self, from: payload.data)
        } catch {
            throw OrderParseError.malformed
        }

        let counted = revision == .v1 ? wire.lines.filter { $0.qty > 0 } : wire.lines
        // Double arithmetic, like legacy: `qty * priceMinor` in Int could trap on overflow.
        let subtotal = wire.lines.reduce(0.0) { $0 + Double($1.qty) * Double($1.priceMinor) }

        let rate: Double
        if let fetched = try await exchangeRate(wire.currency, effects: effects) {
            rate = fetched
        } else if revision == .v3 {
            rate = 1.0
        } else {
            throw OrderParseError.unknownCurrency
        }
        let rule: FloatingPointRoundingRule = revision == .v1 ? .toNearestOrEven : .toNearestOrAwayFromZero
        let total = try minorUnits((subtotal * rate).rounded(rule))

        let summary = OrderSummary(
            orderID: wire.id,
            customerName: wire.customer,
            lineCount: counted.count,
            totalMinor: total,
            currency: wire.currency,
            tags: (wire.tags ?? []).sorted(), // a harmless reordering the normaliser absorbs
            receiptID: UUID().uuidString,
            parsedAt: Date().timeIntervalSince1970
        )
        try await effects.write("orders/\(wire.id)", try cacheEntry(summary))
        return summary
    }
}

/// The rules that make the two parsers comparable, and nothing more.
let orderNormalizer = Normalizer(rules: [
    .ignore(["output", "parsedAt"]),
    .opaqueIdentifier(["output", "receiptID"]),
    .unordered(["output", "tags"]),
])

/// The live side for the demo: an in-memory key-value store with illustrative
/// exchange rates (not real market data). GBP is deliberately missing. It keeps one
/// cache entry per order and is never pruned: fine for a demo session of a few thousand
/// requests, not a model for a real store.
actor DemoStore: EffectPort {
    private var values: [String: Data] = [
        "fx/USD": Data("1".utf8),
        "fx/EUR": Data("1.5".utf8),
        "fx/JPY": Data("0.5".utf8),
    ]

    func read(_ key: String) async throws -> Data? { values[key] }

    func write(_ key: String, _ value: Data) async throws {
        values[key] = value
    }
}

extension Int {
    mutating func saturatingAdd(_ amount: Int) {
        let (sum, overflow) = addingReportingOverflow(amount)
        self = overflow ? (amount > 0 ? Int.max : Int.min) : sum
    }
}

/// Deterministic synthetic order traffic.
struct TrafficGenerator: Sendable {
    private var rng: SplitMix64
    private var counter = 0
    var includeUnknownCurrency = false
    /// GBP orders generated so far, so tests can check the toggle really changes traffic.
    private(set) var unknownCurrencyOrders = 0

    init(seed: UInt64) {
        rng = SplitMix64(seed: seed)
    }

    private static let customers = ["Ana", "Bilal", "Chen", "Dara", "Eli", "Femi", "Goro", "Hana"]
    private static let currencies = ["USD", "EUR", "JPY"]
    private static let tagPool = ["gift", "express", "promo"]

    private mutating func pick<T>(_ items: [T]) -> T? {
        guard !items.isEmpty else { return nil }
        // `items.count` is non-zero here and the remainder is < count, so the index is in range.
        return items[Int(rng.next() % UInt64(items.count))]
    }

    /// The next payload and a subject (simulated install ID) for canary bucketing.
    mutating func next() -> (payload: OrderPayload, subject: String) {
        counter.saturatingAdd(1)
        let currency: String
        if includeUnknownCurrency, rng.next() % 5 == 0 {
            currency = "GBP"
            unknownCurrencyOrders.saturatingAdd(1)
        } else {
            currency = pick(Self.currencies) ?? "USD"
        }
        let lineTotal = Int(rng.next() % 4) + 1
        var lines: [[String: Int]] = []
        for _ in 0..<lineTotal {
            let quantity = rng.next() % 8 == 0 ? 0 : Int(rng.next() % 3) + 1
            let price = Int(rng.next() % 4_900) + 99
            lines.append(["qty": quantity, "priceMinor": price])
        }
        var tags: [String] = []
        for tag in Self.tagPool where rng.next() % 2 == 0 {
            tags.append(tag)
        }
        if rng.next() % 2 == 0 { tags.reverse() }
        let object: [String: Any] = [
            "id": "ord-\(counter)",
            "customer": pick(Self.customers) ?? "Ana",
            "currency": currency,
            "lines": lines,
            "tags": tags,
        ]
        // A dictionary of strings, ints and arrays of them is always valid JSON.
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        let subject = "install-\(rng.next() % 1_000)"
        return (OrderPayload(data: data), subject)
    }
}
