import Foundation

public struct AppSettings: Codable, Equatable, Sendable {
    /// "worst" or a LimitStatus.id (e.g. "session", "weekly_scoped:Fable").
    public var drivingMetricID: String
    public var warnThreshold: Double
    public var criticalThreshold: Double
    public var launchAtLogin: Bool

    public static let worstMetricID = "worst"
    private static let defaultsKey = "settings.v1"

    public init(
        drivingMetricID: String = AppSettings.worstMetricID,
        warnThreshold: Double = 80,
        criticalThreshold: Double = 95,
        launchAtLogin: Bool = true
    ) {
        self.drivingMetricID = drivingMetricID
        self.warnThreshold = warnThreshold
        self.criticalThreshold = criticalThreshold
        self.launchAtLogin = launchAtLogin
    }

    public static func load(from defaults: UserDefaults = .standard) -> AppSettings {
        guard let data = defaults.data(forKey: defaultsKey),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return settings
    }

    public func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
