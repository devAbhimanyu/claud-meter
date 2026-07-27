import AppKit
import ClaudeMeterCore

@MainActor
final class PollScheduler: ObservableObject {
    private let appState: AppState
    private let fetcher = UsageFetcher()
    private let scanner = TranscriptScanner()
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
        do {
            appState.applySuccess(try await fetcher.fetch())
        } catch let error as UsageFetchError {
            appState.applyFailure(error)
        } catch {
            appState.applyFailure(.network(String(describing: error)))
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
