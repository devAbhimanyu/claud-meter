import Foundation

public enum Severity: Sendable, Equatable {
    case normal
    case warn
    case critical

    /// Pure mapping from a utilization percent to the icon severity.
    /// If the user drags critical below warn, warn wins: critical is clamped up.
    public static func of(percent: Double, warnAt: Double, criticalAt: Double) -> Severity {
        let effectiveCritical = max(warnAt, criticalAt)
        if percent >= effectiveCritical { return .critical }
        if percent >= warnAt { return .warn }
        return .normal
    }
}
