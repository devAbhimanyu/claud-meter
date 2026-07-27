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

    // Multi-account switching (see docs/adr/0002).
    @Published private(set) var roster: AccountRoster
    @Published private(set) var activeAccountUuid: String?
    @Published private(set) var switchInProgress = false
    @Published private(set) var switchErrorDescription: String?
    /// Set when a switch completes, so an .unauthorized right after can be
    /// explained as the switched-to account's snapshot being dead.
    private var lastSwitchAt: Date?
    private var lastSwitchEmail: String?

    /// Set by PollScheduler; MenuView calls it on open and via the Refresh button.
    var requestRefresh: (@MainActor () -> Void)?
    /// Set by PollScheduler; AccountsSection calls these.
    var requestSwitch: (@MainActor (String) -> Void)?
    var requestRemoveAccount: (@MainActor (String) -> Void)?
    /// Capture-only refresh (no usage fetch) — the add-account popover's
    /// fast detection loop.
    var requestCapture: (@MainActor () -> Void)?

    /// After this long without a successful fetch, showing severity colors would
    /// be lying — the icon goes gray instead.
    private static let staleAfter: TimeInterval = 15 * 60

    init() {
        settings = AppSettings.load()
        // Persisted roster renders instantly; the first poll refreshes it.
        roster = AccountRoster.load()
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
        // A 401 right after a switch means the restored snapshot is dead —
        // point at the fix rather than the generic "token expired" line.
        if case .unauthorized = error,
           let lastSwitchAt, Date().timeIntervalSince(lastSwitchAt) < 120 {
            let account = lastSwitchEmail ?? "the new account"
            lastErrorDescription = "Switched to \(account), but its saved token was rejected — run claude and /login for that account; ClaudeMeter will re-capture it."
        } else {
            lastErrorDescription = Self.describe(error)
        }
        recomputeIcon()
    }

    // MARK: Accounts

    func applyAccounts(_ newRoster: AccountRoster, active: String?) {
        roster = newRoster
        // Capture returns nil when ~/.claude.json is unreadable; keep the last
        // known active account rather than flickering the UI.
        if active != nil { activeAccountUuid = active }
    }

    func beginSwitch(to accountUuid: String) {
        switchInProgress = true
        switchErrorDescription = nil
        lastSwitchEmail = roster.account(uuid: accountUuid)?.identity.emailAddress
    }

    func finishSwitch(roster newRoster: AccountRoster, active: String) {
        roster = newRoster
        activeAccountUuid = active
        switchInProgress = false
        lastSwitchAt = Date()
        // The displayed snapshot belongs to the previous account; drop it so
        // the UI shows "Connecting…" until the forced poll lands, instead of
        // the old account's bars under the new account's name.
        snapshot = nil
        lastSuccessAt = nil
        recomputeIcon()
    }

    func failSwitch(_ description: String) {
        switchInProgress = false
        switchErrorDescription = description
    }

    /// A running claude session rewrote the credential slot, undoing our
    /// switch (see SwitchOverride in Core). Tell the user what happened.
    func noteSwitchReverted(toActive uuid: String?) {
        let who = uuid.flatMap { roster.account(uuid: $0)?.identity.emailAddress } ?? "the previous account"
        switchErrorDescription = "A running Claude session switched back to \(who). Quit it (or let it idle) and switch again."
    }

    static func describe(_ error: AccountSwitchError) -> String {
        switch error {
        case .unknownAccount:
            return "That account is no longer in the roster."
        case .snapshotMissing:
            return "No stored credentials for this account — sign into it once with /login and ClaudeMeter will re-capture it."
        case .writeVerificationFailed:
            return "Switch failed: the keychain write did not verify. Credentials are unchanged or fully replaced — check with /usage in Claude Code."
        case .keychain(let message):
            return "Switch failed: \(message)"
        }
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
