import Foundation
import XCTest
@testable import ShadowCutover

final class EffectPortTests: XCTestCase {
    func testReplayServesRecordedReadsInOrderThenRepeatsTheLast() async throws {
        let replay = ReplayPort(
            reads: [RecordedRead(key: "k", value: bytes("1")), RecordedRead(key: "k", value: bytes("2"))],
            maxWrites: 4
        )
        let first = try await replay.read("k")
        let second = try await replay.read("k")
        let third = try await replay.read("k")
        XCTAssertEqual([first, second, third], [bytes("1"), bytes("2"), bytes("2")])
    }

    func testReplayRefusesAnUnrecordedKeyRatherThanReadingLive() async {
        let replay = ReplayPort(reads: [], maxWrites: 4)
        do {
            _ = try await replay.read("never")
            XCTFail("expected unrecordedRead")
        } catch {
            XCTAssertEqual(error as? ShadowError, .unrecordedRead)
        }
    }

    func testReplayRethrowsARecordedReadFailure() async {
        let replay = ReplayPort(reads: [RecordedRead(key: "k", value: nil, threw: true)], maxWrites: 0)
        do {
            _ = try await replay.read("k")
            XCTFail("expected replayedReadFailure")
        } catch {
            XCTAssertEqual(error as? ShadowError, .replayedReadFailure)
        }
    }

    func testRecordedReadsWithoutTheThrewFieldStillDecode() throws {
        let old = try JSONDecoder().decode(RecordedRead.self, from: bytes(#"{"key":"k","value":"MQ=="}"#))
        XCTAssertEqual(old, RecordedRead(key: "k", value: bytes("1")))
    }

    func testReplayRecordsANilReadAsAValue() async throws {
        let replay = ReplayPort(reads: [RecordedRead(key: "missing", value: nil)], maxWrites: 0)
        let value = try await replay.read("missing")
        XCTAssertNil(value)
    }

    func testReplayReadsItsOwnWritesAndEnforcesTheWriteBudget() async throws {
        let replay = ReplayPort(reads: [RecordedRead(key: "k", value: bytes("old"))], maxWrites: 1)
        try await replay.write("k", bytes("new"))
        let value = try await replay.read("k")
        XCTAssertEqual(value, bytes("new"))
        do {
            try await replay.write("k2", bytes("x"))
            XCTFail("expected writeBudgetExceeded")
        } catch {
            XCTAssertEqual(error as? ShadowError, .writeBudgetExceeded)
        }
        let writes = await replay.capturedWrites()
        XCTAssertEqual(writes, [EffectWrite(key: "k", value: bytes("new"))])
    }

    func testStagingBuffersWritesUntilCommitThenAppliesThemOnceInOrder() async throws {
        let live = MemoryStore(["k": bytes("live")])
        let staging = StagingPort(base: live, maxEvents: 16)
        try await staging.write("k", bytes("a"))
        try await staging.write("j", bytes("b"))
        let ownRead = try await staging.read("k")
        XCTAssertEqual(ownRead, bytes("a"))
        var liveWrites = await live.writes
        XCTAssertTrue(liveWrites.isEmpty, "nothing reaches live before commit")
        try await staging.commit()
        try await staging.commit()
        liveWrites = await live.writes
        XCTAssertEqual(liveWrites, [EffectWrite(key: "k", value: bytes("a")), EffectWrite(key: "j", value: bytes("b"))])
    }

    func testStagingKeepsEveryWritePastItsRecordingBudget() async throws {
        let live = MemoryStore()
        let staging = StagingPort(base: live, maxEvents: 1)
        try await staging.write("a", bytes("1"))
        try await staging.write("b", bytes("2"))
        try await staging.commit()
        let liveWrites = await live.writes
        XCTAssertEqual(liveWrites.count, 2, "no side effect is dropped")
        let log = await staging.log()
        XCTAssertTrue(log.overflowed, "but the run is marked so it is not compared")
    }

    func testRecordingKeepsForwardingPastItsBudget() async throws {
        let live = MemoryStore()
        let recorder = RecordingPort(base: live, maxEvents: 1)
        try await recorder.write("a", bytes("1"))
        try await recorder.write("b", bytes("2"))
        let liveWrites = await live.writes
        XCTAssertEqual(liveWrites.count, 2, "the user's writes are never dropped")
        let log = await recorder.log()
        XCTAssertEqual(log.writes.count, 1)
        XCTAssertTrue(log.overflowed)
    }
}

final class ReporterAndCorpusTests: XCTestCase {
    private func fp(_ path: String) -> DivergenceFingerprint {
        DivergenceFingerprint(feature: "f", candidateRevision: "r", stage: .shadow, shadowSide: .candidate,
                              signature: ["valueMismatch@\(path)"], truncated: false)
    }

    func testReporterQueuesEachFingerprintOnceAndCounts() async {
        let reporter = FingerprintReporter()
        let first = await reporter.ingest(fp("a"))
        let again = await reporter.ingest(fp("a"))
        XCTAssertTrue(first)
        XCTAssertFalse(again)
        let drained = await reporter.drainPending()
        XCTAssertEqual(drained.map(\.signature), [["valueMismatch@a"]])
        let empty = await reporter.drainPending()
        XCTAssertTrue(empty.isEmpty)
        let top = await reporter.top(5)
        XCTAssertEqual(top.first?.count, 2)
    }

    func testReporterMemoryIsBounded() async {
        let reporter = FingerprintReporter(capacity: 3, maxPending: 2)
        for name in ["a", "b", "c", "d"] { await reporter.ingest(fp(name)) }
        let tracked = await reporter.top(10)
        XCTAssertEqual(tracked.count, 3)
        XCTAssertFalse(tracked.contains { $0.fingerprint.signature == ["valueMismatch@a"] }, "least recently seen is evicted")
        let pending = await reporter.drainPending()
        XCTAssertEqual(pending.count, 2)
        let dropped = await reporter.droppedPending
        XCTAssertEqual(dropped, 2)
    }

    func testAFingerprintSeenOnlyWhileTheQueueWasFullIsStillUploaded() async {
        let reporter = FingerprintReporter(capacity: 10, maxPending: 1)
        await reporter.ingest(fp("a"))
        let whileFull = await reporter.ingest(fp("b"))
        XCTAssertFalse(whileFull)
        let first = await reporter.drainPending()
        XCTAssertEqual(first.map(\.signature), [["valueMismatch@a"]])
        // b is never seen again, yet the next drain hands it over...
        let second = await reporter.drainPending()
        XCTAssertEqual(second.map(\.signature), [["valueMismatch@b"]])
        // ...exactly once.
        let again = await reporter.ingest(fp("b"))
        XCTAssertFalse(again)
        let third = await reporter.drainPending()
        XCTAssertTrue(third.isEmpty)
    }

    func testAFingerprintEvictedAndSeenAgainBeforeADrainIsQueuedOnce() async {
        let reporter = FingerprintReporter(capacity: 1, maxPending: 10)
        await reporter.ingest(fp("a"))
        await reporter.ingest(fp("b")) // evicts a from tracking; a is still pending
        await reporter.ingest(fp("a")) // back before the drain
        let batch = await reporter.drainPending()
        XCTAssertEqual(batch.map(\.signature), [["valueMismatch@a"], ["valueMismatch@b"]])
    }

    func testCorpusKeepsOneCasePerFingerprintUpToCapacity() async {
        let corpus = RegressionCorpus(capacity: 2)
        func regression(_ id: UInt64) -> RegressionCase {
            RegressionCase(feature: "f", candidateRevision: "r", fingerprintID: id, signature: [],
                           input: Data(), reads: [], expected: .null)
        }
        let a = await corpus.capture(regression(1))
        let duplicate = await corpus.capture(regression(1))
        let b = await corpus.capture(regression(2))
        let overflow = await corpus.capture(regression(3))
        XCTAssertEqual([a, duplicate, b, overflow], [true, false, true, false])
        let all = await corpus.all()
        XCTAssertEqual(all.map(\.fingerprintID), [1, 2])
    }
}
