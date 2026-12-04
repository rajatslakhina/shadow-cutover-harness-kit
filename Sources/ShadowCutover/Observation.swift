import Foundation

/// What one implementation did on one run, before it becomes a comparable document.
enum Observed<Output: Sendable>: Sendable {
    case value(Output)
    /// The implementation threw. Error identity is not compared: legacy and candidate
    /// rarely share error types, so "both failed" is a match and "one failed" is a
    /// divergence at `outcome`.
    case failed
}

/// Builds the document that is normalised and diffed:
///
/// ```json
/// { "outcome": "value" | "failed",
///   "output":  <encoded Output> | null,
///   "writes":  [ { "key": "...", "value": <JSON if the bytes parse, else base64> } ] }
/// ```
///
/// Writes are part of the comparison on purpose. A candidate that returns the right
/// answer but writes a different cache entry, or an extra one, has changed behaviour.
/// Normalisation rules address writes by path, e.g. `["writes", "*", "value", "updatedAt"]`.
enum ObservationDocument {
    static func make<Output: Encodable & Sendable>(_ observed: Observed<Output>, writes: [EffectWrite]) -> CanonicalValue? {
        var members: [String: CanonicalValue] = [:]
        switch observed {
        case .value(let output):
            guard let encoded = try? CanonicalValue(encoding: output) else { return nil }
            members["outcome"] = .string("value")
            members["output"] = encoded
        case .failed:
            members["outcome"] = .string("failed")
            members["output"] = .null
        }
        members["writes"] = .array(writes.map { write in
            let value = (try? CanonicalValue(json: write.value)) ?? .string(write.value.base64EncodedString())
            return .object(["key": .string(write.key), "value": value])
        })
        return .object(members)
    }
}

/// The outcome of racing an operation against a deadline.
enum RaceResult<T: Sendable>: Sendable {
    case value(T)
    case threw(any Error)
    case timedOut
}

enum Deadline {
    /// Runs `operation` and a sleeper concurrently and returns whichever finishes first.
    ///
    /// Swift cancellation is cooperative: on timeout the operation is cancelled, but the
    /// task group still waits for it to return. A candidate that ignores cancellation
    /// therefore keeps holding its shadow slot until it finishes. That is deliberate:
    /// the slot count then reflects work that is really still running, and
    /// `ShadowBudget.maxConcurrentShadows` stops a stuck candidate from piling up more.
    static func race<T: Sendable>(
        timeout: Duration,
        _ operation: @escaping @Sendable () async throws -> T
    ) async -> RaceResult<T> {
        await withTaskGroup(of: RaceResult<T>.self) { group in
            group.addTask {
                do {
                    return .value(try await operation())
                } catch {
                    return .threw(error)
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                    return .timedOut
                } catch {
                    return .threw(error) // the shadow task itself was cancelled
                }
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
    }
}

extension Int {
    /// `+= 1` that stops at `Int.max` instead of trapping.
    mutating func saturatingIncrement() {
        if self < Int.max { self += 1 }
    }
}
