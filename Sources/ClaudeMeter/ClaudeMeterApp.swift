import SwiftUI
import ClaudeMeterCore

@main
struct ClaudeMeterApp: App {
    @StateObject private var state: AppState
    @StateObject private var scheduler: PollScheduler

    init() {
        // Keep the app out of the Dock when run as a bare executable (`swift run`);
        // the bundled .app also declares LSUIElement.
        NSApplication.shared.setActivationPolicy(.accessory)

        let appState = AppState()
        _state = StateObject(wrappedValue: appState)
        _scheduler = StateObject(wrappedValue: PollScheduler(appState: appState))
        LaunchAtLogin.apply(appState.settings.launchAtLogin)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(state)
        } label: {
            // The label is rendered from launch, so this is the reliable
            // place to start polling (MenuBarExtra scenes have no onAppear).
            Image(nsImage: state.iconImage)
                .task { scheduler.startIfNeeded() }
        }
        .menuBarExtraStyle(.window)
    }
}
