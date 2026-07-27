import AppKit
import ClaudeMeterCore

@MainActor
final class PollScheduler: ObservableObject {
    private let appState: AppState
    private let fetcher = UsageFetcher()
    private let scanner = TranscriptScanner()
    private let accountManager = AccountManager()
    private var loop: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?

    static let activeInterval: TimeInterval = 60
    static let idleInterval: TimeInterval = 300
    /// A transcript write within this window means a Claude session is live.
    static let activityWindow: TimeInterval = 10 * 60

    init(appState: AppState) {
        self.appState = appState
    }

    func startIfNeeded() {
        guard loop == nil else { return }
        appState.requestRefresh = { [weak self] in self?.pollNow() }
        appState.requestSwitch = { [weak self] accountUuid in
            self?.performSwitch(to: accountUuid)
        }
        appState.requestCapture = { [weak self] in self?.captureNow() }
        appState.requestRemoveAccount = { [weak self] accountUuid in
            self?.performRemove(of: accountUuid)
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                // Re-resolve through the shared observer target to avoid
                // capturing non-Sendable self in the notification closure.
                PollScheduler.wakeTarget?.pollNow()
            }
        }
        Self.wakeTarget = self
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                let interval = await self.nextInterval()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private static weak var wakeTarget: PollScheduler?

    func pollNow() {
        Task { await poll() }
    }

    private func poll() async {
        appState.applyToday(await scanner.todaySummary())
        // Auto-capture: registers whoever is logged in and refreshes their
        // credential snapshot with the newest rotated tokens.
        let capture = await accountManager.captureCurrent()
        appState.applyAccounts(capture.roster, active: capture.activeAccountUuid)
        if capture.revertedByLiveSession {
            appState.noteSwitchReverted(toActive: capture.activeAccountUuid)
        }
        do {
            let snapshot = try await fetcher.fetch()
            appState.applySuccess(snapshot)
            if let uuid = capture.activeAccountUuid {
                let roster = await accountManager.recordUsage(snapshot, for: uuid)
                appState.applyAccounts(roster, active: uuid)
            }
        } catch let error as UsageFetchError {
            appState.applyFailure(error)
        } catch {
            appState.applyFailure(.network(String(describing: error)))
        }
    }

    /// Capture-only tick: registers/refreshes accounts without touching the
    /// usage endpoint. The add-account popover polls this every few seconds —
    /// keychain + file reads are free, hitting the undocumented API isn't.
    func captureNow() {
        Task {
            let capture = await accountManager.captureCurrent()
            appState.applyAccounts(capture.roster, active: capture.activeAccountUuid)
        }
    }

    private func performSwitch(to accountUuid: String) {
        appState.beginSwitch(to: accountUuid)
        Task {
            do {
                let roster = try await accountManager.switchTo(accountUuid: accountUuid)
                // The cached token belongs to the outgoing account.
                await fetcher.invalidateCachedToken()
                appState.finishSwitch(roster: roster, active: accountUuid)
                pollNow()
            } catch let error as AccountSwitchError {
                appState.failSwitch(AppState.describe(error))
            } catch {
                appState.failSwitch("Switch failed: \(error.localizedDescription)")
            }
        }
    }

    private func performRemove(of accountUuid: String) {
        Task {
            do {
                let roster = try await accountManager.remove(accountUuid: accountUuid)
                appState.applyAccounts(roster, active: nil)
            } catch let error as AccountSwitchError {
                appState.failSwitch(AppState.describe(error))
            } catch {
                appState.failSwitch("Remove failed: \(error.localizedDescription)")
            }
        }
    }

    private func nextInterval() async -> TimeInterval {
        let lastActivity = await Task.detached(priority: .utility) {
            TranscriptActivity.lastActivity()
        }.value
        if let lastActivity, Date().timeIntervalSince(lastActivity) < Self.activityWindow {
            return Self.activeInterval
        }
        return Self.idleInterval
    }
}
