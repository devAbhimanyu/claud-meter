import ClaudeMeterCore

func severityTests(_ t: inout TestRun) {
    t.begin("severity threshold boundaries")
    t.expect(Severity.of(percent: 0, warnAt: 80, criticalAt: 95) == .normal, "0% is normal")
    t.expect(Severity.of(percent: 79.9, warnAt: 80, criticalAt: 95) == .normal, "just under warn is normal")
    t.expect(Severity.of(percent: 80, warnAt: 80, criticalAt: 95) == .warn, "at warn is warn")
    t.expect(Severity.of(percent: 94.9, warnAt: 80, criticalAt: 95) == .warn, "just under critical is warn")
    t.expect(Severity.of(percent: 95, warnAt: 80, criticalAt: 95) == .critical, "at critical is critical")
    t.expect(Severity.of(percent: 100, warnAt: 80, criticalAt: 95) == .critical, "100% is critical")

    t.begin("severity with equal thresholds")
    t.expect(Severity.of(percent: 89, warnAt: 90, criticalAt: 90) == .normal, "under equal thresholds is normal")
    t.expect(Severity.of(percent: 90, warnAt: 90, criticalAt: 90) == .critical, "at equal thresholds is critical")

    t.begin("severity clamps critical below warn")
    t.expect(Severity.of(percent: 75, warnAt: 80, criticalAt: 70) == .normal, "no critical band under warn line")
    t.expect(Severity.of(percent: 80, warnAt: 80, criticalAt: 70) == .critical, "warn line becomes critical when clamped")
}
