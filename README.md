# ShadowCutover

**Don't review an agent's rewrite line by line. Make its behaviour checkable on real traffic.**
A Swift package for replacing legacy code in an iOS app with code a coding agent wrote:
run the new code in the shadow of the old one on real requests, compare what each did
(including its side effects), ship only the *shape* of each difference off the phone,
and cut over through a state machine that promotes slowly and rolls back fast.

[![CI](https://github.com/rajatslakhina/shadow-cutover-harness-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/shadow-cutover-harness-kit/actions/workflows/ci.yml)
![Swift 6](https://img.shields.io/badge/Swift-6-orange) ![iOS 17+ · macOS 14+](https://img.shields.io/badge/platforms-iOS%2017%2B%20·%20macOS%2014%2B-blue) ![License: MIT](https://img.shields.io/badge/license-MIT-lightgrey)

Demo app: (link added once the companion repo is published)

## Why this matters

When Anthropic [migrated its Messages API from Python to Rust](https://www.anthropic.com/research/migrating-api-to-rust),
Claude wrote a first version of the core request path in about a week. Trusting it was
the hard part. The existing integration tests were coupled to the Python implementation
(an audit of the ported tests found more than 100 weakened assertions), and in April the
Rust version passed about 98% of its tests while only about a quarter of inputs matched
on production traffic. What closed the gap was shadowing: run both versions on live
requests, record the *shape* of each difference rather than the user's data, group the
differences by fingerprint (one bug tends to leave the same fingerprint on every request
it affects), and have agents fix each kind and add a test that fails on the old code,
with engineers reviewing each fix before it reached production. In
the post's words, verification, not generation, had become the bottleneck.

Most iOS apps have their own legacy service: a hand-rolled JSON parser, an Objective-C
repository on Core Data, a pricing routine nobody wants to touch. A coding agent will
rewrite it in an afternoon. Shipping that rewrite to millions of phones, where a rollback
waits on App Store review, needs the same kind of verification, but a phone changes the
problem:

- **The shadow must not cause side effects.** Running the candidate "just to compare"
  must not write to the database twice, fire an analytics event or call the network.
- **Outputs are noisy.** Timestamps, freshly minted UUIDs and set-like arrays differ on
  every run even when the behaviour is identical.
- **User data must stay on the phone.** You need to know *that* and *where* the two
  implementations disagree, not *what* the user's order contained.
- **Cutover needs a state machine, not a flag.** Shadow, canary, primary with fallback,
  then legacy can go, with promotion evidence-gated and rollback fast.

This package is those four pieces as code, plus the regression loop that turns each
recorded difference into a case an agent must make pass. Each piece is tested against an
implementation built to break the property it claims.

| In the Rust migration | In this package |
|---|---|
| Replay the model's output to the Rust side, so both work from the same input | `ReplayPort` replays the serving side's recorded reads into the shadow |
| Record where a difference is and how big, not the text | `DivergenceFingerprint`: `kind@path-shape`, no values |
| Group differences by fingerprint, one row per bug | Stable FNV-1a fingerprint id; `FingerprintReporter` de-duplicates |
| Agents fix each kind and add a test that fails on the old code | `RegressionCorpus` + `RegressionReplayer`. One difference: the article's agents saw only fingerprints and wrote their own reproductions; capturing real inputs here is an internal-build-only shortcut. |
| Cut over without taking the service offline | `CutoverController`: shadow → canary → primary with fallback |

## How it works

```mermaid
flowchart LR
    R[request] --> H[ShadowHarness]
    H -- snapshot: stage, epoch --> C[CutoverController]
    H -- serving side --> S["legacy or candidate<br/>RecordingPort / StagingPort → live"]
    S --> U[response to the user]
    S -. recorded reads .-> D["detached shadow task<br/>other side on ReplayPort"]
    D --> N["Normalizer → Differ"]
    N -- match / divergence / failure --> C
    N -- path-only fingerprint --> F[FingerprintReporter]
    N -. opt-in, internal builds .-> X[RegressionCorpus]
```

1. **One port for all side effects.** Both implementations take an `EffectPort`
   (`read(key)`, `write(key, value)`). The harness decides what is behind it:

   | Role | Port | Reads | Writes |
   |---|---|---|---|
   | legacy, serving | `RecordingPort` | live, recorded | live, recorded |
   | candidate, serving (canary, primary) | `StagingPort` | live, recorded | buffered, committed only if the candidate returns |
   | candidate, `candidateOnly` | the live port | live | live (no fallback, so no staging, as legacy did) |
   | either side, shadow | `ReplayPort` | the serving side's recorded reads | captured, never reach live |

   The shadow sees exactly the data the serving side saw, so a difference in output is a
   difference in logic, not in timing. A shadow that reads a key the serving side never
   read fails with `unrecordedRead` instead of quietly going live.

2. **Compare documents, not types.** Each run becomes
   `{ "outcome", "output", "writes" }` as a `CanonicalValue` tree. Writes are compared too:
   a candidate that returns the right answer but writes a different cache entry has changed
   behaviour. `Normalizer` rules (`ignore`, `unordered`, `opaqueIdentifier`, `tolerance`)
   remove the noise you cannot inject away. `Differ` reports each difference as a path
   and a kind, with a cap on the number reported and on recursion depth.

3. **Only fingerprints leave the device.** A `DivergenceFingerprint` is a sorted set of
   `kind@path-shape` strings such as `valueMismatch@output.lines.*.qty`. It holds no
   values, array indices become `*`, and keys that look like data (`jane@example.com`,
   `orders/ord-17`) become `<key>`. Its id is a stable FNV-1a hash, so the same bug on a
   million phones is one row, and it is the same row on every launch.

4. **A per-feature cutover state machine.** `CutoverController` moves
   `shadow → canary → primaryWithFallback → candidateOnly`. Promotion needs at least
   `minComparisons` comparisons in the evidence window, both the divergence and failure
   rates within budget, and a minimum dwell, and it never passes the `maxStage` remote
   config allows. Rollback needs no more evidence than promotion (`validated()` enforces
   it) and goes straight back to `shadow`. Lowering `maxStage` demotes at once: that is the
   kill switch. While serving, a candidate error counts against the candidate only if
   legacy then handles the same input; an input both reject is a match. (In
   `candidateOnly`, where there is no fallback, every error counts unless the caller
   cancelled the request.)

   Evidence is unbiased by sampling: each request gets one admission decision up front
   (sampled, and a shadow slot reserved, held through the serving call until the shadow's
   evidence is recorded; `candidateOnly` has no shadow and takes no slot). Only admitted requests feed the window, whether
   their evidence comes from the serving side (a fallback, a shared failure, a
   `candidateOnly` success) or from the shadow comparison.

5. **Divergences become regression tests.** In internal builds, `RegressionCapture`
   stores each new divergence's input, recorded reads and legacy observation.
   `RegressionReplayer` replays a case against a candidate offline. That is the loop to
   hand a coding agent: make every recorded case pass without editing the expected
   observations.

## Usage

```swift
import ShadowCutover

let reporter = FingerprintReporter()
let controller = try CutoverController(
    feature: "order-parser",
    candidateRevision: "2026.12.1",      // a new candidate build starts again in shadow
    config: remoteConfig                 // validated; invalid or stale configs are rejected
)

let harness = ShadowHarness<OrderPayload, OrderSummary>(
    controller: controller,
    legacy:    { payload, effects in try await LegacyOrderParser.parse(payload, effects: effects) },
    candidate: { payload, effects in try await OrderParser.parse(payload, effects: effects) },
    normalizer: Normalizer(rules: [
        .ignore(["output", "parsedAt"]),
        .opaqueIdentifier(["output", "receiptID"]),
        .unordered(["output", "tags"]),
    ]),
    reporter: reporter
)

let served = try await harness.execute(payload, subject: installID, live: liveStore)
show(served.value)   // never waits on the comparison

// Later, on the app's own schedule: upload new fingerprints (paths and kinds only).
let batch = await reporter.drainPending()
try await telemetry.upload(batch)
```

Add it to a project:

```swift
.package(url: "https://github.com/rajatslakhina/shadow-cutover-harness-kit.git", from: "1.0.8")
```

## Design decisions

| Decision | Why | Rejected alternative |
|---|---|---|
| Side effects only through an injected `EffectPort` | It is the only way to make shadowing safe. It also gives the shadow the exact data the serving side read. | Shadow against a copy of the database: expensive on a phone, and still different from what the serving side read. |
| Shadow runs **after** the serving side, from recorded reads | The user never waits, and the inputs are identical. | Run both concurrently: the user's latency becomes max(legacy, candidate), and reads can differ between the two runs. |
| Candidate writes are staged while it serves (canary and primary) | If the candidate throws, nothing it did has happened, so legacy can serve the request from scratch. In `candidateOnly` there is no fallback, so the candidate writes live. | Let the candidate write live and fall back on error: half-applied writes, then legacy applies them again. |
| Compare canonical documents, writes included | The two implementations rarely share a Swift type, and paths are what fingerprints and rules need. | `Equatable` on a shared output type: forces the rewrite to keep the old model, and says nothing about writes. |
| Fingerprints are paths and kinds only, with redacted keys | Enough to find the bug, nothing worth leaking. | Upload sampled payloads: the fastest way to turn a migration into a privacy incident. |
| Promotion slow, rollback fast and straight to shadow | Being wrong costs more on the way up than on the way down. | Symmetric thresholds, or stepping down one stage: keeps a bad candidate serving some users while evidence accumulates. |
| Evidence is tagged with an epoch | A slow shadow that started under one routing cannot count towards the next stage. | A plain counter: a comparison that started in `canary` could promote `shadow`. |
| `candidateOnly` needs a human to raise `maxStage` | "Legacy can be deleted" is a decision, not a threshold. | Auto-promote all the way: removes the fallback on the strength of local evidence alone. |
| FNV-1a for buckets and fingerprint ids | Stable across launches and devices. | `Hasher`: seeded per process, so canary users would flip and every fingerprint would look new. |
| The demo dashboard (`ShadowCutoverUI`) lives in the package | `swift test` then pins every scenario the demo README describes (held, promoted, rolled back, replayed). | Keep the lab only in the app: its claims would rest on screenshots, with no test behind them. |

## Bounded by construction

- Admitted requests holding a slot per harness (from admission, through the serving call,
  until the shadow's evidence is recorded): `ShadowBudget.maxConcurrentShadows`
  (default 2). Under concurrent load this caps how many requests produce evidence, so the
  effective sampling rate can fall below `samplingRate`. When it is full, requests are served
  but not admitted (`.saturated`): nothing is queued, and neither successes nor failures
  from those requests count.
- Shadow wall-clock: `timeout` (default 250 ms, clamped to 1 ms–60 s). A candidate shadow
  that times out counts as a candidate failure; a legacy shadow that times out is skipped.
- Shadow writes: `maxShadowWrites` (default 64). Recorded serving-side events:
  `maxRecordedEvents` (default 256); past it the request is served but not compared.
- Divergences per comparison: 32, then the fingerprint is marked truncated. Normaliser
  and differ recursion depth: 128; deeper subtrees are reported as `depthExceeded`
  (not compared), never assumed equal. `canonicalString` stops at the same depth and
  writes `<deep>` for anything below it.
- Evidence window: a fixed ring buffer (capacity clamped to 1–100,000). Transition log: 32 entries. Fingerprints tracked:
  256 (least recently seen evicted), at most 64 queued for upload. Regression corpus: 50.
- No trapping arithmetic on inputs: config values are validated (NaN, ranges, a dwell of
  at most 30 days) before use, rates are compared as `count > rate × total` so nothing
  divides, counters saturate, and integer tolerance checks use overflow-reporting
  subtraction.

## Honest limits

- **The port is a contract, not a sandbox.** A candidate that calls `URLSession` or
  `FileManager` directly bypasses isolation, and the harness cannot detect it. Enforce it
  in the module graph: the candidate's module should not be able to import anything that
  performs I/O.
- **There is no memory budget.** Swift cannot attribute heap use to a task. Memory is
  bounded indirectly, through the concurrency, write, recording and divergence caps.
- **The shadow costs CPU and battery.** Every sampled request runs a second
  implementation on the device. The mitigations are the sampling rate, background
  priority and the concurrency cap; pick the rate per feature.
- **Timeouts are cooperative.** A candidate that ignores cancellation keeps its shadow
  slot, and the harness itself (the shadow task holds it), until it returns. The
  concurrency cap stops a stuck candidate from piling up more.
- **The controller is per process.** Its window, epoch and dwell clock live in memory, so
  they restart on every launch and do not combine evidence across devices. Pass
  `initialStage` from persisted or remote state; otherwise a long dwell (the default is
  a day) will in practice never elapse inside one app session. Fleet-wide decisions are
  made by people (or a backend) from uploaded fingerprints and rates (the rates come from
  `controller.stats` and `harness.counters`, which the app uploads itself), and expressed
  through `maxStage`. The on-device controller only moves within that cap and rolls back
  locally.
- **At primary, legacy is the shadow, and it can only replay what the candidate read.** If
  legacy needs a read the candidate skipped, the comparison is skipped
  (`legacyShadowFailed`) rather than counted, so a candidate that silently drops a read
  produces no evidence at that stage. Watch the skip counters, and catch such drops in
  shadow, where the candidate replays legacy's reads and fails loudly.
- **Some equivalences are approximations.** Errors match on "both failed", not on error
  type. `opaqueIdentifier` checks type, not reuse of the same ID across fields. Unordered
  arrays sort by serialisation, so a tolerance does not apply across their elements.
  Non-integer numbers compare as `Double`.
- `StagingPort.commit()` is ordered, not atomic: the same guarantee legacy code that
  writes directly already gave.
- Key redaction is a heuristic unless you pass an allowlist. A dictionary keyed by
  first names would pass the field-name test, so features with data-shaped keys should
  set `RedactionPolicy(allowedKeys:)`.
- Regression cases contain user data by design. Capture them only in internal builds.
- The regression corpus and the reporter's counts live in memory. Export the corpus with
  `exportJSON()` before the process ends. `drainPending()` hands over each fingerprint at
  most once while it is tracked, without counts. One seen while the queue is full is
  counted in `droppedPending` and handed over by a later drain, unless it is evicted from
  tracking first; an evicted one is queued again if it returns.

## What's in the package

| Module | Contents |
|---|---|
| `ShadowCutover` | `ShadowHarness`, `ShadowBudget`, `RegressionCapture`, `CutoverController`, `CutoverConfig`, `EffectPort` (`RecordingPort`, `StagingPort`, `ReplayPort`), `CanonicalValue`, `Normalizer`, `Differ`, `DivergenceFingerprint`, `RedactionPolicy`, `FingerprintReporter`, `RegressionCorpus`, `RegressionReplayer`, `StableHash`, `StableBucket`, `SplitMix64` |
| `ShadowCutoverUI` | `CutoverLabView` and `CutoverLab`: a dashboard that drives the real harness with synthetic order traffic, a legacy parser and three hand-written candidate revisions that simulate typical agent-rewrite bugs. |

## Tests

106 XCTest cases (93 for `ShadowCutover`, 13 for `ShadowCutoverUI`). The ones that matter
most check a property against an implementation built to break it:

- a candidate that writes an analytics event in shadow: the write never reaches the live
  store, and the extra write is reported as a divergence;
- a candidate that reads a key legacy never read: the shadow fails with `unrecordedRead`
  and the live store sees no such read;
- a candidate that writes and then throws while serving: none of its writes reach live,
  legacy serves, and the failure is counted; an input both sides reject is not;
- a slow shadow that finishes after a rollback: its evidence is dropped, not counted in
  the new stage;
- a candidate that fails on 1 input in 400 with 10% sampling and a 2% budget: it stays
  at primary, because unsampled failures are not evidence any more than unsampled
  successes are;
- a read that threw on the serving side replays as the same failure, and a candidate
  output that cannot be encoded counts against the candidate, as does a
  `CancellationError` the candidate throws itself; only the caller's cancellation is
  exempt, whatever error it surfaces as (a `URLError(.cancelled)`, say);
- every serving path (shared failure, fallback, failed commit, legacy error, caller
  cancellation) returns its slot, and a request still serving holds its slot so a
  concurrent one is reported saturated; `waitForShadows()` stays blocked while a shadow
  is parked between recording its evidence and reporting its fingerprint;
- a candidate that puts an e-mail address in its output: the fingerprint names the path
  and contains neither the address nor any digit;
- the regression replayer reports the buggy candidate as still diverging, and passes only
  the fix; in the lab, v1's recorded divergences all pass against v2 before it serves;
- bucket and fingerprint ids are checked against literals computed outside Swift, so
  swapping in the process-seeded `Hasher` fails the test;
- 2^53 + 1 vs 2^53 diverges (it would not through `Double`), and normalisation rules are
  tested both with and without the rule, so each is shown to matter.

## Verification

Run on macOS with Xcode 27.2 (Swift 6.4.2), after `rm -rf .build`:

- `swift build -Xswiftc -warnings-as-errors`: **Build complete**, no warnings.
- `swift test -Xswiftc -warnings-as-errors`: **106 tests, 0 failures**.
- CI (`.github/workflows/ci.yml`, on GitHub's `macos-15` runner) repeats the clean build and
  the tests with warnings as errors, and builds both libraries for the iOS Simulator.
  Results are on the [Actions page](https://github.com/rajatslakhina/shadow-cutover-harness-kit/actions).

## License

MIT
