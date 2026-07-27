import Foundation

/// Micro test harness: this machine has no Xcode, and the Command Line Tools'
/// Testing.framework is incomplete, so tests run as a plain executable.
struct TestRun {
    var checks = 0
    var failures = 0
    private var currentTest = ""

    mutating func begin(_ name: String) {
        currentTest = name
        print("• \(name)")
    }

    mutating func expect(_ ok: Bool, _ label: String, line: UInt = #line) {
        checks += 1
        if !ok {
            failures += 1
            print("  ✗ \(label)  [\(currentTest), line \(line)]")
        }
    }

    mutating func fail(_ label: String, line: UInt = #line) {
        expect(false, label, line: line)
    }
}

@main
struct TestMain {
    static func main() async {
        var t = TestRun()
        do {
            try usageDecodingTests(&t)
            severityTests(&t)
            pricingTests(&t)
            try await scannerTests(&t)
            try await accountTests(&t)
        } catch {
            t.fail("unexpected error thrown: \(error)")
        }
        if t.failures == 0 {
            print("PASS — \(t.checks) checks")
            exit(0)
        } else {
            print("FAILED — \(t.failures) of \(t.checks) checks failed")
            exit(1)
        }
    }
}
