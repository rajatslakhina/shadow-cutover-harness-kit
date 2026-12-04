import ShadowCutover
import SwiftUI

/// A dashboard for one feature's cutover: the stage, the evidence window against its
/// budget, what the fingerprints say, and the timeline of decisions.
///
/// The host owns the `CutoverLab` (for example in `@State` on its `App`), so the lab
/// and its harness are created once, not on every re-initialisation of this view.
public struct CutoverLabView: View {
    private let lab: CutoverLab
    private let autoplay: LabScenario?
    private let onAutoplayFinished: (@MainActor () -> Void)?

    /// - Parameter onAutoplayFinished: called once the scripted scenario has finished
    ///   (the demo uses it to tell its screenshot script the screen is final).
    public init(lab: CutoverLab, autoplay: LabScenario? = nil, onAutoplayFinished: (@MainActor () -> Void)? = nil) {
        self.lab = lab
        self.autoplay = autoplay
        self.onAutoplayFinished = onAutoplayFinished
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    StagePipeline(current: lab.stage, canaryPercent: lab.canaryPercent)
                    evidenceCard
                    fingerprintCard
                    controls
                    timelineCard
                }
                .padding()
            }
            .navigationTitle("Shadow cutover")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .task {
            if let autoplay {
                await lab.play(autoplay)
                onAutoplayFinished?()
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(CutoverLab.feature) · candidate \(lab.revisionName)")
                .font(.headline)
            Text("Simulated agent-written Codable parser vs. the legacy JSONSerialization one. \(lab.revisionSummary)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let note = lab.configurationNote {
                Text(note).font(.footnote).foregroundStyle(.orange)
            }
        }
    }

    private var evidenceCard: some View {
        Card(title: "Evidence window · last \(lab.stats.capacity) samples · this stage") {
            HStack {
                Metric(label: "match", value: lab.stats.matches, tint: .green)
                Metric(label: "diverge", value: lab.stats.divergences, tint: .red)
                Metric(label: "fail", value: lab.stats.candidateFailures, tint: .orange)
            }
            RateBar(
                label: "Divergence",
                rate: lab.stats.divergenceRate,
                budget: lab.budget.maxDivergenceRate,
                hasData: lab.stats.comparisons > 0
            )
            RateBar(
                label: "Candidate failures",
                rate: lab.stats.failureRate,
                budget: lab.budget.maxCandidateFailureRate,
                hasData: lab.stats.total > 0
            )
            Text(promotionText)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("Served: legacy \(lab.counters.servedByLegacy) · candidate \(lab.counters.servedByCandidate) · fallbacks \(lab.counters.fallbacks)")
                .font(.footnote.monospacedDigit())
        }
    }

    private static let timelineLimit = 4

    private var promotionText: String {
        if lab.stage >= lab.maxStage {
            return "At the furthest stage remote config allows (\(lab.maxStage)). Going further is a human decision."
        }
        let needed = lab.budget.minComparisons
        if lab.stats.comparisons < needed {
            return "Promotion needs \(needed) comparisons inside budget: \(lab.stats.comparisons)/\(needed)."
        }
        if lab.isOverBudget {
            return "Held: the window is over budget. Ship a fixed candidate; a new revision starts again in shadow."
        }
        return "Evidence is in; promotion waits for the minimum dwell."
    }

    private var fingerprintCard: some View {
        Card(title: "What leaves the device") {
            if lab.fingerprints.isEmpty {
                Text("No divergence fingerprints for this candidate yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(lab.fingerprints, id: \.fingerprint.id) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("×\(entry.count)  #\(String(entry.fingerprint.id, radix: 16).prefix(8))")
                            .font(.caption.bold().monospacedDigit())
                        ForEach(entry.fingerprint.signature, id: \.self) { line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text("Paths and kinds only: no order IDs, names or amounts. Counts are since this candidate shipped; the evidence window above holds only the last \(lab.stats.capacity) samples.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("Regression cases kept on this device for replay: \(lab.regressionCases) (internal builds only; they contain the order).")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack {
                Button("Run 50 requests") { Task { await lab.run(requests: 50) } }
                    .buttonStyle(.borderedProminent)
                Button(lab.hasNextRevision ? "Ship next candidate" : "Latest shipped") {
                    Task { await lab.shipNextRevision() }
                }
                .buttonStyle(.bordered)
                .disabled(!lab.hasNextRevision)
            }
            Toggle("GBP orders (no exchange rate on file)", isOn: Binding(
                get: { lab.unknownCurrencyTraffic },
                set: { lab.setUnknownCurrencyTraffic($0) }
            ))
            .font(.subheadline)
        }
        .disabled(lab.isRunning)
    }

    private var timelineCard: some View {
        Card(title: "Timeline (newest first)") {
            ForEach(lab.events.suffix(Self.timelineLimit).reversed()) { event in
                Text(event.text)
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if lab.events.count > Self.timelineLimit {
                Text("… \(lab.events.count - Self.timelineLimit) earlier")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct StagePipeline: View {
    let current: CutoverStage
    let canaryPercent: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(CutoverStage.allCases, id: \.self) { stage in
                Text(label(for: stage))
                    .font(.caption.bold())
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.horizontal, 4)
                    .background(background(for: stage), in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(stage == current ? Color.white : Color.primary)
                    .accessibilityLabel(stage == current ? "\(label(for: stage)), current stage" : label(for: stage))
            }
        }
    }

    private func label(for stage: CutoverStage) -> String {
        stage == .canary ? "canary \(canaryPercent)%" : stage.description
    }

    private func background(for stage: CutoverStage) -> Color {
        if stage == current { return .accentColor }
        return stage < current ? Color.green.opacity(0.25) : Color.secondary.opacity(0.15)
    }
}

private struct Card<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.bold())
            content
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct Metric: View {
    let label: String
    let value: Int
    let tint: Color

    var body: some View {
        VStack {
            Text("\(value)").font(.title2.bold().monospacedDigit()).foregroundStyle(tint)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct RateBar: View {
    let label: String
    let rate: Double
    let budget: Double
    let hasData: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.caption)
                Spacer()
                Text(hasData ? "\(percent(rate)) / budget \(percent(budget))" : "no data / budget \(percent(budget))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(overBudget ? .red : .secondary)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule()
                        .fill(overBudget ? Color.red : Color.green)
                        .frame(width: proxy.size.width * fill)
                    Rectangle()
                        .fill(Color.primary)
                        .frame(width: 2, height: 10)
                        .offset(x: proxy.size.width * budgetMark - 1)
                }
            }
            .frame(height: 10)
        }
    }

    private var overBudget: Bool { hasData && rate > budget }

    /// The bar spans 0 to four times the budget, so the budget mark sits at a quarter
    /// and small rates stay visible. Floor of 1% keeps a zero budget drawable.
    private var scale: Double { max(budget.isFinite ? budget * 4 : 0, 0.01) }

    private var budgetMark: CGFloat {
        guard budget.isFinite else { return 0 }
        return CGFloat(min(max(budget / scale, 0), 1))
    }

    /// Fraction of the bar to fill, clamped to 0...1 whatever the inputs.
    private var fill: CGFloat {
        guard hasData, rate.isFinite else { return 0 }
        return CGFloat(min(max(rate / scale, 0), 1))
    }

    private func percent(_ value: Double) -> String {
        value.isFinite ? value.formatted(.percent.precision(.fractionLength(1))) : "—"
    }
}
