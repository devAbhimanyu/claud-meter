import AppKit
import SwiftUI
import ClaudeMeterCore

@MainActor
final class AppState: ObservableObject {
    @Published private(set) var snapshot: UsageSnapshot?
    @Published private(set) var todaySummary: TodaySummary?
    @Published private(set) var lastSuccessAt: Date?
    @Published private(set) var lastErrorDescription: String?
    @Published private(set) var iconState: IconState = .disconnected
    /// Settings-pane icon preview; overrides the computed state while set.
    @Published var debugForcedState: IconState? {
        didSet { recomputeIcon() }
    }
    @Published var settings: AppSettings {
        didSet {
            guard oldValue != settings else { return }
            settings.save()
            recomputeIcon()
        }
    }

    /// Set by PollScheduler; MenuView calls it on open and via the Refresh button.
    var requestRefresh: (@MainActor () -> Void)?

    /// After this long without a successful fetch, showing severity colors would
    /// be lying — the icon goes gray instead.
    private static let staleAfter: TimeInterval = 15 * 60

    init() {
        settings = AppSettings.load()
    }

    var iconImage: NSImage { IconRenderer.image(for: iconState) }

    var drivingLimit: LimitStatus? {
        guard let snapshot, !snapshot.limits.isEmpty else { return nil }
        if settings.drivingMetricID != AppSettings.worstMetricID,
           let chosen = snapshot.limit(id: settings.drivingMetricID) {
            return chosen
        }
        // "Worst of all", and the fallback when the configured limit vanished.
        return snapshot.worst
    }

    func severity(of limit: LimitStatus) -> Severity {
        Severity.of(
            percent: limit.percent,
            warnAt: settings.warnThreshold,
            criticalAt: settings.criticalThreshold
        )
    }

    func applySuccess(_ snap: UsageSnapshot) {
        snapshot = snap
        lastSuccessAt = snap.fetchedAt
        lastErrorDescription = nil
        recomputeIcon()
    }

    func applyToday(_ summary: TodaySummary) {
        todaySummary = summary
    }

    func applyFailure(_ error: UsageFetchError) {
        lastErrorDescription = Self.describe(error)
        recomputeIcon()
    }

    private func recomputeIcon() {
        if let debugForcedState {
            iconState = debugForcedState
            return
        }
        let fresh = lastSuccessAt.map { Date().timeIntervalSince($0) < Self.staleAfter } ?? false
        guard fresh, let limit = drivingLimit else {
            iconState = .disconnected
            return
        }
        iconState = IconState(severity(of: limit))
    }

    static func describe(_ error: UsageFetchError) -> String {
        switch error {
        case .keychainUnavailable:
            return "Can't read Claude Code credentials — is Claude Code signed in?"
        case .tokenParseFailed:
            return "Unrecognized credential format in the Keychain."
        case .unauthorized:
            return "Token expired — use Claude Code once to refresh it."
        case .http(let code):
            return "Usage API returned HTTP \(code)."
        case .network(let message):
            return "Network error: \(message)"
        case .decodeFailed:
            return "Usage API response format changed — re-run scripts/probe-usage.sh."
        }
    }
}
