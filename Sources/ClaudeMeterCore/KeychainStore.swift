import Foundation

// MARK: - Subprocess seam

/// Runs /usr/bin/security so tests never touch the real keychain.
public protocol SecurityCLIRunning: Sendable {
    /// Spawns /usr/bin/security with `arguments`; if `stdin` is non-nil it is
    /// piped to standard input followed by EOF.
    func run(arguments: [String], stdin: Data?) throws -> (status: Int32, stdout: Data, stderr: Data)
}

public struct SecurityCLIRunner: SecurityCLIRunning {
    public init() {}

    public func run(arguments: [String], stdin: Data?) throws -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        if stdin != nil { process.standardInput = Pipe() }
        try process.run()
        if let stdin, let inPipe = process.standardInput as? Pipe {
            try inPipe.fileHandleForWriting.write(contentsOf: stdin)
            try inPipe.fileHandleForWriting.close()
        }
        // Drain before waitUntilExit so a large payload can't deadlock the pipe.
        let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
        let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, stdout, stderr)
    }
}

// MARK: - Store

public enum KeychainStoreError: Error, Sendable, Equatable {
    case unavailable(String)
    case itemNotFound
    /// Post-write read-back returned different bytes than were written.
    case writeVerificationFailed
    case invalidName(String)
}

/// Generic-password read/write/delete via /usr/bin/security (not SecItem*):
/// ad-hoc re-signing on every rebuild changes this app's code identity, which
/// would re-trigger Keychain consent prompts, while the Apple-signed `security`
/// binary keeps its grants. Same rationale as KeychainTokenProvider.readToken().
///
/// Secrets never appear in argv: reads come back on stdout, and writes go
/// through `security -i` (interactive mode) with the command — including the
/// hex-encoded secret via -X — piped over stdin, invisible to `ps`.
public struct KeychainStore: Sendable {
    private let runner: SecurityCLIRunning

    public init(runner: SecurityCLIRunning = SecurityCLIRunner()) {
        self.runner = runner
    }

    /// security(1) exit code for errSecItemNotFound.
    private static let notFoundStatus: Int32 = 44

    public func readPassword(service: String, account: String? = nil) throws -> Data {
        var args = ["find-generic-password", "-s", service, "-w"]
        if let account { args += ["-a", account] }
        let result: (status: Int32, stdout: Data, stderr: Data)
        do {
            result = try runner.run(arguments: args, stdin: nil)
        } catch {
            throw KeychainStoreError.unavailable(error.localizedDescription)
        }
        guard result.status == 0 else {
            if result.status == Self.notFoundStatus { throw KeychainStoreError.itemNotFound }
            throw KeychainStoreError.unavailable(Self.message(from: result.stderr))
        }
        var output = result.stdout
        // -w appends exactly one trailing newline.
        if output.last == UInt8(ascii: "\n") { output.removeLast() }
        // -w prints hex instead of raw bytes for non-UTF-8 payloads; the blobs
        // we store are JSON, so treat an all-hex non-JSON payload as hex output.
        if let text = String(data: output, encoding: .utf8),
           !text.isEmpty, text.allSatisfy(\.isHexDigit), text.count.isMultiple(of: 2),
           output.first != UInt8(ascii: "{"),
           let decoded = Data(hexString: text) {
            return decoded
        }
        return output
    }

    /// Writes (creating or replacing) a generic password. The secret travels
    /// hex-encoded on stdin, then is read back and byte-compared as a guard
    /// against silent interactive-mode failures.
    public func writePassword(service: String, account: String, label: String? = nil, secret: Data) throws {
        let hex = secret.map { String(format: "%02x", $0) }.joined()
        var command = try "add-generic-password -U -s \(Self.quoted(service)) -a \(Self.quoted(account))"
        if let label { command += try " -l \(Self.quoted(label))" }
        command += " -X \(hex)\n"
        let result: (status: Int32, stdout: Data, stderr: Data)
        do {
            result = try runner.run(arguments: ["-i"], stdin: Data(command.utf8))
        } catch {
            throw KeychainStoreError.unavailable(error.localizedDescription)
        }
        guard result.status == 0 else {
            throw KeychainStoreError.unavailable(Self.message(from: result.stderr))
        }
        guard let readBack = try? readPassword(service: service, account: account),
              readBack == secret else {
            throw KeychainStoreError.writeVerificationFailed
        }
    }

    /// Reads an item's acct attribute without touching the secret (no -w).
    /// Output contains a line like: "acct"<blob>="manyu"
    public func accountAttribute(service: String) throws -> String? {
        let result: (status: Int32, stdout: Data, stderr: Data)
        do {
            result = try runner.run(arguments: ["find-generic-password", "-s", service], stdin: nil)
        } catch {
            throw KeychainStoreError.unavailable(error.localizedDescription)
        }
        guard result.status == 0 else {
            if result.status == Self.notFoundStatus { throw KeychainStoreError.itemNotFound }
            throw KeychainStoreError.unavailable(Self.message(from: result.stderr))
        }
        guard let text = String(data: result.stdout, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("\"acct\""),
                  let openQuote = trimmed.range(of: "=\""),
                  trimmed.hasSuffix("\"") else { continue }
            return String(trimmed[openQuote.upperBound..<trimmed.index(before: trimmed.endIndex)])
        }
        return nil
    }

    public func deletePassword(service: String, account: String) throws {
        let args = ["delete-generic-password", "-s", service, "-a", account]
        let result: (status: Int32, stdout: Data, stderr: Data)
        do {
            result = try runner.run(arguments: args, stdin: nil)
        } catch {
            throw KeychainStoreError.unavailable(error.localizedDescription)
        }
        guard result.status == 0 else {
            if result.status == Self.notFoundStatus { throw KeychainStoreError.itemNotFound }
            throw KeychainStoreError.unavailable(Self.message(from: result.stderr))
        }
    }

    /// The interactive-mode tokenizer honors double quotes (verified against
    /// a live `security -i`); names containing quotes or control characters
    /// are rejected rather than escaped, since none of ours ever do.
    public static func quoted(_ name: String) throws -> String {
        guard !name.contains("\""), !name.contains("\\"),
              name.allSatisfy({ !$0.isNewline }) else {
            throw KeychainStoreError.invalidName(name)
        }
        return "\"\(name)\""
    }

    private static func message(from stderr: Data) -> String {
        String(data: stderr, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "security failed"
    }
}

extension Data {
    init?(hexString: String) {
        guard hexString.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
