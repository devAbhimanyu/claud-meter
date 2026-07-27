import Foundation

/// Seam so tests never scan real processes.
public protocol ProcessQuerying: Sendable {
    func isProcessRunning(named name: String) -> Bool
}

public struct PgrepQuery: ProcessQuerying {
    public init() {}

    public func isProcessRunning(named name: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", name]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0  // 0 = at least one match
    }
}

/// Best-effort detection of a running Claude Code CLI, gating the pre-switch
/// warning (never a hard lock). Honest fuzziness: `pgrep -x claude` misses
/// renamed binaries or node-wrapped launches, and matches any process that
/// happens to be called "claude". The desktop-app check needs AppKit
/// (NSRunningApplication) and lives in the app target, OR-ed with this.
public struct ClaudeProcessDetector: Sendable {
    private let query: ProcessQuerying

    public init(query: ProcessQuerying = PgrepQuery()) {
        self.query = query
    }

    public func claudeCLILikelyRunning() -> Bool {
        query.isProcessRunning(named: "claude")
    }
}
