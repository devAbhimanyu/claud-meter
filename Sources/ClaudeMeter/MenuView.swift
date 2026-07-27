import SwiftUI
import ClaudeMeterCore

struct MenuView: View {
    @EnvironmentObject private var state: AppState
    @State private var showingSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(showingSettings ? "Settings" : "Claude Usage")
                    .font(.headline)
                Spacer()
                Button {
                    showingSettings.toggle()
                } label: {
                    Image(systemName: showingSettings ? "chevron.backward" : "gearshape")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(showingSettings ? "Back" : "Settings")
            }

            if showingSettings {
                SettingsView()
            } else {
                statusBody
            }

            Divider()
            HStack {
                Text(footerLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Refresh") { state.requestRefresh?() }
                    .font(.caption)
                Button("Quit") { NSApp.terminate(nil) }
                    .font(.caption)
                    .keyboardShortcut("q")
            }
        }
        .padding(12)
        .frame(width: 320)
        .onAppear { state.requestRefresh?() }
    }

    @ViewBuilder
    private var statusBody: some View {
        if let snapshot = state.snapshot {
            ForEach(snapshot.limits) { limit in
                LimitRow(limit: limit)
            }
            if snapshot.limits.isEmpty {
                Text("No limits reported for this account.")
                    .foregroundStyle(.secondary)
            }
            if let error = state.lastErrorDescription {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } else if let error = state.lastErrorDescription {
            Label(error, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .font(.callout)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Connecting…").foregroundStyle(.secondary)
            }
        }
        // Outside the snapshot branch: switching back must stay possible even
        // while disconnected or right after a failed switch.
        AccountsSection()
        if state.snapshot != nil {
            TodaySummarySection()
        }
    }

    private var footerLabel: String {
        guard let at = state.lastSuccessAt else { return "No data yet" }
        return "As of \(at.formatted(date: .omitted, time: .shortened))"
    }
}

struct LimitRow: View {
    @EnvironmentObject private var state: AppState
    let limit: LimitStatus

    private var severity: Severity { state.severity(of: limit) }
    private var isDriving: Bool { state.drivingLimit?.id == limit.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(limit.displayName)
                    .fontWeight(isDriving ? .semibold : .regular)
                if isDriving {
                    Text("· icon")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("This limit drives the menu bar icon color")
                }
                Spacer()
                Text("\(Int(limit.percent.rounded()))%")
                    .monospacedDigit()
                    .fontWeight(.medium)
            }
            ProgressView(value: min(max(limit.percent, 0), 100), total: 100)
                .tint(barColor)
            if let reset = resetLabel {
                Text(reset)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var barColor: Color? {
        switch severity {
        case .normal: return nil // default accent
        case .warn: return .orange
        case .critical: return .red
        }
    }

    private var resetLabel: String? {
        guard let date = limit.resetsAt else { return nil }
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) {
            return "resets \(time)"
        }
        let day = date.formatted(.dateTime.weekday(.abbreviated))
        return "resets \(day) \(time)"
    }
}

struct TodaySummarySection: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        if let summary = state.todaySummary, !summary.isEmpty {
            Divider()
            HStack(alignment: .firstTextBaseline) {
                // Transcript lines carry no account id, so with several
                // accounts the local numbers are inherently mixed.
                Text(state.roster.accounts.count > 1 ? "Today (all accounts)" : "Today")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("local transcripts · est. API cost")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ForEach(summary.byModel) { usage in
                HStack(alignment: .firstTextBaseline) {
                    Text(usage.shortName)
                    Spacer()
                    Text("in \(Self.abbreviate(usage.inputTokens)) · out \(Self.abbreviate(usage.outputTokens)) · cache \(Self.abbreviate(usage.cacheTokens))")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    Text(Self.cost(Pricing.estimatedCostUSD(for: usage)))
                        .monospacedDigit()
                        .font(.caption)
                        .frame(minWidth: 44, alignment: .trailing)
                }
                .font(.callout)
            }
            if summary.byModel.count > 1 {
                let total = Pricing.totalEstimatedCostUSD(for: summary)
                HStack {
                    Text("Total")
                        .fontWeight(.medium)
                    Spacer()
                    Text(Self.cost(total.cost) + (total.hasUnknownModels ? " + ?" : ""))
                        .monospacedDigit()
                        .fontWeight(.medium)
                }
                .font(.callout)
            }
        }
    }

    private static func abbreviate(_ count: Int) -> String {
        switch count {
        case ..<1000: return "\(count)"
        case ..<1_000_000: return String(format: "%.1fK", Double(count) / 1000)
        default: return String(format: "%.1fM", Double(count) / 1_000_000)
        }
    }

    private static func cost(_ dollars: Double?) -> String {
        guard let dollars else { return "—" }
        return String(format: "$%.2f", dollars)
    }
}
