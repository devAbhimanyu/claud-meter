import Foundation
import ServiceManagement

enum LaunchAtLogin {
    /// No-op when running unbundled (`swift run`): SMAppService needs a real .app.
    static func apply(_ enabled: Bool) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Unregistering while not registered lands here; nothing to do.
            NSLog("LaunchAtLogin: \(error.localizedDescription)")
        }
    }
}
