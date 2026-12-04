# ShadowCutover

**Review 20% of the code, prove 100% of the behaviour.** A Swift package for replacing
legacy code in an iOS app with code a coding agent wrote, without anyone reading every
line: run the new code in the shadow of the old one on real traffic, compare what each
did, and cut over only when the evidence says they behave the same.

[![CI](https://github.com/rajatslakhina/shadow-cutover-harness-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/shadow-cutover-harness-kit/actions/workflows/ci.yml)
![Swift 6](https://img.shields.io/badge/Swift-6-orange) ![iOS 17+ · macOS 14+](https://img.shields.io/badge/platforms-iOS%2017%2B%20·%20macOS%2014%2B-blue) ![License: MIT](https://img.shields.io/badge/license-MIT-lightgrey)

Demo app: (added after the companion repo is pushed — see below)

## Why this matters

Anthropic recently described [moving the API that serves Claude from Python to Rust](https://www.anthropic.com/research/migrating-api-to-rust).
The team had no Rust experts and did not do strict line-by-line review of the generated
code. The new service shadowed the old one on production traffic until the responses
matched, and engineers looked closely at only about 20% of the code. In their words: "as
long as you can boil something down to make it verifiable, you don't have to look at
every line."

Most iOS apps have their own version of that legacy service: a hand-rolled JSON parser,
an Objective-C repository on Core Data, a pricing routine nobody wants to touch. A coding
agent will happily rewrite it in an afternoon. The hard part is what comes next: how does
a team ship code that nobody read line by line, to millions of phones, where rolling
back takes days of App Store review?

An app is not a server, so the server recipe does not carry over as-is:

- **The shadow must not cause side effects.** Running the candidate "just to compare"
  must not write to the database twice, fire an analytics event or call the network.
- **Outputs are noisy.** Timestamps, freshly minted UUIDs and set-like arrays differ on
  every run even when the behaviour is identical.
- **User data must stay on the phone.** You need to know *that* and *where* the two
  implementations disagree, not *what* the user's order contained.
- **Cutover needs a state machine, not a flag.** Shadow, canary, primary with fallback,
  then legacy can go, with promotion slow and evidence-gated and rollback fast.

This package is those four pieces as code, each tested against implementations that
deliberately break the property it claims.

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
   | candidate, serving | `StagingPort` | live, recorded | buffered, committed only if the candidate returns |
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
   `shadow → canary → primaryWithFallback → candidateOnly`. Promotion needs a full window
   of comparisons within the divergence and failure budgets, plus a minimum dwell, and
   never passes the `maxStage` remote config allows. Rollback needs less evidence and goes
   straight back to `shadow`. Lowering `maxStage` demotes at once: that is the kill switch.

5. **Divergences become regression tests.** In internal builds, `RegressionCapture`
   stores each new divergence's input, recorded reads and legacy observation.
   `RegressionReplayer` replays a case against a candidate offline. That is the loop to
   hand a coding agent: make every recorded case pass without editing the expected
   observations.

## Usage

```swift
import ShadowCutover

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
```

Add it to a project:

```swift
.package(url: "https://github.com/rajatslakhina/shadow-cutover-harness-kit.git", from: "1.0.0")
```

## Design decisions

| Decision | Why | Rejected alternative |
|---|---|---|
| Side effects only through an injected `EffectPort` | It is the only way to make shadowing safe. It also gives the shadow the exact data the serving side read. | Shadow against a copy of the database: expensive on a phone, and still different from what the serving side read. |
| Shadow runs **after** the serving side, from recorded reads | The user never waits, and the inputs are identical. | Run both concurrently: the user's latency becomes max(legacy, candidate), and reads can differ between the two runs. |
| Candidate writes are staged while it serves | If the candidate throws, nothing it did has happened, so legacy can serve the request from scratch. | Let the candidate write live and fall back on error: half-applied writes, then legacy applies them again. |
| Compare canonical documents, writes included | The two implementations rarely share a Swift type, and paths are what fingerprints and rules need. | `Equatable` on a shared output type: forces the rewrite to keep the old model, and says nothing about writes. |
| Fingerprints are paths and kinds only, with redacted keys | Enough to find the bug, nothing worth leaking. | Upload sampled payloads: the fastest way to turn a migration into a privacy incident. |
| Promotion slow, rollback fast and straight to shadow | Being wrong costs more on the way up than on the way down. | Symmetric thresholds, or stepping down one stage: keeps a bad candidate serving some users while evidence accumulates. |
| Evidence is tagged with an epoch | A slow shadow that started under one routing cannot count towards the next stage. | A plain counter: a comparison that started in `canary` could promote `shadow`. |
| `candidateOnly` needs a human to raise `maxStage` | "Legacy can be deleted" is a decision, not a threshold. | Auto-promote all the way: removes the fallback on the strength of local evidence alone. |
| FNV-1a for buckets and fingerprint ids | Stable across launches and devices. | `Hasher`: seeded per process, so canary users would flip and every fingerprint would look new. |

## Bounded by construction

- Comparisons in flight per harness: `ShadowBudget.maxConcurrentShadows` (default 2). When it is
  full, comparison is skipped (`.saturated`), never queued.
- Shadow wall-clock: `timeout` (default 250 ms); a timeout counts as a candidate failure.
- Shadow writes: `maxShadowWrites` (default 64). Recorded serving-side events:
  `maxRecordedEvents` (default 256); past it the request is served but not compared.
- Divergences per comparison: 32, then the fingerprint is marked truncated. Normaliser
  and differ recursion depth: 128.
- Evidence window: a fixed ring buffer. Transition log: 32 entries. Fingerprints tracked:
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
- **Timeouts are cooperative.** A candidate that ignores cancellation keeps its shadow
  slot until it returns. The concurrency cap stops a stuck candidate from piling up more.
- **The controller is per process.** Its window lives in memory, so it does not persist
  across launches or combine evidence across devices. In this design, fleet-wide decisions
  are made by people (or a backend) from uploaded fingerprints and rates, and expressed
  through `maxStage`. The on-device controller only moves within that cap and rolls back
  locally.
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

## What's in the package

| Module | Contents |
|---|---|
| `ShadowCutover` | `ShadowHarness`, `CutoverController`, `CutoverConfig`, `EffectPort` (`RecordingPort`, `StagingPort`, `ReplayPort`), `CanonicalValue`, `Normalizer`, `Differ`, `DivergenceFingerprint`, `RedactionPolicy`, `FingerprintReporter`, `RegressionCorpus`, `RegressionReplayer`, `StableHash`, `StableBucket`, `SplitMix64` |
| `ShadowCutoverUI` | `CutoverLabView` and `CutoverLab`: a dashboard that drives the real harness with synthetic order traffic, a legacy parser and three agent-written candidate revisions. |

## Tests

75 XCTest cases (65 for `ShadowCutover`, 10 for `ShadowCutoverUI`). The ones that matter
most check a property against an implementation built to break it:

- a candidate that writes an analytics event in shadow: the write never reaches the live
  store, and the extra write is reported as a divergence;
- a candidate that reads a key legacy never read: the shadow fails with `unrecordedRead`
  and the live store sees no such read;
- a candidate that writes and then throws while serving: none of its writes reach live,
  legacy serves, and the failure is counted;
- a candidate that puts an e-mail address in its output: the fingerprint names the path
  and contains neither the address nor any digit;
- the regression replayer reports the buggy candidate as still diverging, and passes only
  the fix;
- bucket and fingerprint ids are checked against literals computed outside Swift, so
  swapping in the process-seeded `Hasher` fails the test;
- 2^53 + 1 vs 2^53 diverges (it would not through `Double`), and normalisation rules are
  tested both with and without the rule, so each is shown to matter.

## Verification

Run on macOS with Xcode 27.2 (Swift 6.4.2), after `rm -rf .build`:

- `swift build -Xswiftc -warnings-as-errors`: **Build complete**, no warnings.
- `swift test -Xswiftc -warnings-as-errors`: **75 tests, 0 failures**.
- CI (`.github/workflows/ci.yml`, on GitHub's `macos-15` runner) repeats the clean build and
  the tests with warnings as errors, and builds both libraries for the iOS Simulator.
  Results are on the [Actions page](https://github.com/rajatslakhina/shadow-cutover-harness-kit/actions).

## License

MIT
