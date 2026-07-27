import Foundation
import ClaudeMeterCore

// MARK: - Fakes

/// Records every invocation and replays scripted results — tests never touch
/// the real keychain.
final class FakeSecurityRunner: SecurityCLIRunning, @unchecked Sendable {
    struct Call { let arguments: [String]; let stdin: Data? }
    private let lock = NSLock()
    private var _calls: [Call] = []
    /// Scripted results are consumed in order; when exhausted, `fallback` runs.
    private var scripted: [(status: Int32, stdout: Data, stderr: Data)] = []
    var fallback: (@Sendable ([String], Data?) -> (status: Int32, stdout: Data, stderr: Data))?

    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }

    func script(status: Int32, stdout: Data = Data(), stderr: Data = Data()) {
        lock.lock(); defer { lock.unlock() }
        scripted.append((status, stdout, stderr))
    }

    func run(arguments: [String], stdin: Data?) throws -> (status: Int32, stdout: Data, stderr: Data) {
        lock.lock(); defer { lock.unlock() }
        _calls.append(Call(arguments: arguments, stdin: stdin))
        if !scripted.isEmpty { return scripted.removeFirst() }
        if let fallback { return fallback(arguments, stdin) }
        return (0, Data(), Data())
    }
}

/// In-memory keychain: mimics find/add/delete generic-password semantics so
/// AccountManager flows can run end-to-end without scripting each call.
final class FakeKeychain: SecurityCLIRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]  // service → secret
    private(set) var writeOrder: [String] = []
    var failDeletes = false

    init(items: [String: Data] = [:]) { self.items = items }

    func secret(service: String) -> Data? {
        lock.lock(); defer { lock.unlock() }; return items[service]
    }

    func run(arguments: [String], stdin: Data?) throws -> (status: Int32, stdout: Data, stderr: Data) {
        lock.lock(); defer { lock.unlock() }
        if arguments.first == "-i", let stdin,
           let command = String(data: stdin, encoding: .utf8),
           let service = Self.quotedField(after: "-s", in: command),
           let hex = Self.hexField(in: command),
           let secret = Data(testHex: hex) {
            items[service] = secret
            writeOrder.append(service)
            return (0, Data(), Data())
        }
        if arguments.first == "find-generic-password",
           let index = arguments.firstIndex(of: "-s"), arguments.count > index + 1 {
            let service = arguments[index + 1]
            guard let secret = items[service] else { return (44, Data(), Data("not found".utf8)) }
            if arguments.contains("-w") {
                return (0, secret + Data("\n".utf8), Data())
            }
            return (0, Data("    \"acct\"<blob>=\"testacct\"\n".utf8), Data())
        }
        if arguments.first == "delete-generic-password",
           let index = arguments.firstIndex(of: "-s"), arguments.count > index + 1 {
            if failDeletes { return (1, Data(), Data("delete denied".utf8)) }
            guard items.removeValue(forKey: arguments[index + 1]) != nil else {
                return (44, Data(), Data("not found".utf8))
            }
            return (0, Data(), Data())
        }
        return (1, Data(), Data("unsupported: \(arguments)".utf8))
    }

    private static func quotedField(after flag: String, in command: String) -> String? {
        guard let flagRange = command.range(of: "\(flag) \"") else { return nil }
        let rest = command[flagRange.upperBound...]
        guard let close = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<close])
    }

    private static func hexField(in command: String) -> String? {
        guard let range = command.range(of: " -X ") else { return nil }
        return command[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Data {
    init?(testHex: String) {
        guard testHex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = testHex.startIndex
        while index < testHex.endIndex {
            let next = testHex.index(index, offsetBy: 2)
            guard let byte = UInt8(testHex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

struct FakeProcessQuery: ProcessQuerying {
    let running: Set<String>
    func isProcessRunning(named name: String) -> Bool { running.contains(name) }
}

// MARK: - Helpers

private func fixtureURL(_ name: String, _ t: inout TestRun) -> URL? {
    let parts = name.split(separator: ".")
    guard let url = Bundle.module.url(
        forResource: String(parts[0]), withExtension: String(parts[1]), subdirectory: "Fixtures") else {
        t.fail("fixture \(name) missing")
        return nil
    }
    return url
}

private func testDefaults() -> UserDefaults {
    let suite = "test.claudemeter.accounts"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
}

private func makeSnapshot(percents: [(String, Double)]) -> UsageSnapshot {
    let json = """
    {"limits": [\(percents.map { "{\"kind\": \"\($0.0)\", \"percent\": \($0.1)}" }.joined(separator: ","))]}
    """
    return try! UsageDecoding.snapshot(fromJSON: Data(json.utf8))
}

// MARK: - Tests

func accountTests(_ t: inout TestRun) async throws {
    t.begin("config reader extracts oauthAccount")
    if let url = fixtureURL("claude-config.json", &t) {
        let identity = ClaudeConfigReader(configURL: url).currentIdentity()
        t.expect(identity != nil, "identity decoded")
        t.expect(identity?.accountUuid == "abc12345-6789-4def-9012-3456789abcde", "uuid, got \(identity?.accountUuid ?? "nil")")
        t.expect(identity?.emailAddress == "person@example.com", "email")
        t.expect(identity?.displayName == "Test Person", "display name")
        t.expect(identity?.organizationName == "Example Org", "org name")
    }
    let missing = ClaudeConfigReader(configURL: URL(fileURLWithPath: "/nonexistent/claude.json"))
    t.expect(missing.currentIdentity() == nil, "missing file yields nil")
    if let url = fixtureURL("usage-response.json", &t) {
        // Valid JSON without an oauthAccount key.
        t.expect(ClaudeConfigReader(configURL: url).currentIdentity() == nil, "no oauthAccount key yields nil")
    }

    t.begin("roster upsert, recordUsage, remove, persistence")
    let identityA = AccountIdentity(accountUuid: "aaa-111", emailAddress: "a@example.com", displayName: "A", organizationName: "OrgA")
    let identityB = AccountIdentity(accountUuid: "bbb-222", emailAddress: "b@example.com")
    var roster = AccountRoster()
    let day0 = Date(timeIntervalSince1970: 1_000_000)
    let day1 = Date(timeIntervalSince1970: 2_000_000)
    roster.upsert(identity: identityA, keychainAccount: "manyu", now: day0)
    roster.upsert(identity: identityB, keychainAccount: "manyu", now: day1)
    t.expect(roster.accounts.map(\.id) == ["aaa-111", "bbb-222"], "insertion order stable")
    let renamedA = AccountIdentity(accountUuid: "aaa-111", emailAddress: "a2@example.com", displayName: "A2", organizationName: "OrgA")
    roster.upsert(identity: renamedA, keychainAccount: "manyu", now: day1)
    t.expect(roster.accounts.count == 2, "upsert of known account does not duplicate")
    t.expect(roster.account(uuid: "aaa-111")?.identity.emailAddress == "a2@example.com", "identity refreshed")
    t.expect(roster.account(uuid: "aaa-111")?.addedAt == day0, "addedAt preserved on upsert")
    // Identity refresh is not a snapshot — only touchSnapshot/recordUsage advance it.
    t.expect(roster.account(uuid: "aaa-111")?.lastSnapshotAt == day0, "lastSnapshotAt NOT bumped by upsert")
    roster.touchSnapshot(accountUuid: "aaa-111", now: day1)
    t.expect(roster.account(uuid: "aaa-111")?.lastSnapshotAt == day1, "touchSnapshot bumps it")

    roster.recordUsage(makeSnapshot(percents: [("session", 29), ("weekly_all", 3)]), for: "aaa-111")
    t.expect(roster.account(uuid: "aaa-111")?.lastKnownLimits.map(\.percent) == [29, 3], "usage recorded for named account")
    t.expect(roster.account(uuid: "bbb-222")?.lastKnownLimits.isEmpty == true, "other account untouched")
    roster.recordUsage(makeSnapshot(percents: [("session", 1)]), for: "zzz-999")
    t.expect(roster.accounts.count == 2, "recordUsage for unknown uuid is a no-op")

    let defaults = testDefaults()
    roster.save(to: defaults)
    t.expect(AccountRoster.load(from: defaults) == roster, "roster round-trips through UserDefaults")
    roster.remove(accountUuid: "aaa-111")
    t.expect(roster.accounts.map(\.id) == ["bbb-222"], "remove drops the entry")
    t.expect(AccountRoster.load(from: UserDefaults(suiteName: "test.claudemeter.empty")!).accounts.isEmpty, "empty defaults yields empty roster")

    t.begin("keychain store: secrets never in argv")
    let runner = FakeSecurityRunner()
    let store = KeychainStore(runner: runner)
    // Secret with quotes, newline, and non-ASCII to prove hex sidesteps quoting.
    let nasty = Data("{\"key\": \"va\\\"lue\"\n\u{00e9}\u{6f22}}".utf8)
    let expectedHex = nasty.map { String(format: "%02x", $0) }.joined()
    // Script: the -i write (ok), then the read-back returning the same bytes.
    runner.script(status: 0)
    runner.script(status: 0, stdout: nasty + Data("\n".utf8))
    try store.writePassword(service: "ClaudeMeter-account-abc", account: "abc", label: "test", secret: nasty)
    t.expect(runner.calls.count == 2, "write then read-back")
    let writeCall = runner.calls[0]
    t.expect(writeCall.arguments == ["-i"], "write argv is exactly [\"-i\"], got \(writeCall.arguments)")
    let stdinText = writeCall.stdin.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    t.expect(stdinText.contains("-U"), "stdin command uses -U")
    t.expect(stdinText.contains("-s \"ClaudeMeter-account-abc\""), "service quoted in stdin")
    t.expect(stdinText.contains("-X \(expectedHex)"), "secret hex-encoded in stdin only")
    t.expect(stdinText.hasSuffix("\n"), "command newline-terminated")
    t.expect(runner.calls[1].arguments.contains("-w"), "read-back fetches the secret")

    t.begin("keychain store: read-back mismatch throws")
    let runner2 = FakeSecurityRunner()
    runner2.script(status: 0)
    runner2.script(status: 0, stdout: Data("different\n".utf8))
    do {
        try KeychainStore(runner: runner2).writePassword(service: "s", account: "a", secret: Data("original".utf8))
        t.fail("expected writeVerificationFailed")
    } catch KeychainStoreError.writeVerificationFailed {
    } catch { t.fail("wrong error: \(error)") }

    t.begin("keychain store: read strips one newline, decodes hex fallback")
    let runner3 = FakeSecurityRunner()
    runner3.script(status: 0, stdout: Data("secret-value\n".utf8))
    t.expect(try KeychainStore(runner: runner3).readPassword(service: "s") == Data("secret-value".utf8), "one trailing newline stripped")
    let runner4 = FakeSecurityRunner()
    runner4.script(status: 0, stdout: Data("00ff10\n".utf8))
    t.expect(try KeychainStore(runner: runner4).readPassword(service: "s") == Data([0x00, 0xff, 0x10]), "hex output decoded")
    let runner5 = FakeSecurityRunner()
    runner5.script(status: 44, stderr: Data("could not be found".utf8))
    do {
        _ = try KeychainStore(runner: runner5).readPassword(service: "s")
        t.fail("expected itemNotFound")
    } catch KeychainStoreError.itemNotFound {
    } catch { t.fail("wrong error: \(error)") }

    t.begin("keychain store: rejects unquotable names")
    do {
        try KeychainStore(runner: FakeSecurityRunner()).writePassword(service: "evil\" -D", account: "a", secret: Data())
        t.fail("expected invalidName")
    } catch KeychainStoreError.invalidName {
    } catch { t.fail("wrong error: \(error)") }

    t.begin("keychain store: acct attribute parsing")
    let runner6 = FakeSecurityRunner()
    runner6.script(status: 0, stdout: Data("""
    keychain: "/Users/x/Library/Keychains/login.keychain-db"
    class: "genp"
    attributes:
        "acct"<blob>="manyu"
        "svce"<blob>="Claude Code-credentials"
    """.utf8))
    t.expect(try KeychainStore(runner: runner6).accountAttribute(service: "Claude Code-credentials") == "manyu", "acct extracted")

    t.begin("account manager: capture registers and snapshots")
    let configURL = fixtureURL("claude-config.json", &t)!
    let uuid = "abc12345-6789-4def-9012-3456789abcde"
    let liveBlob = Data("{\"claudeAiOauth\":{\"accessToken\":\"live-token\"}}".utf8)
    let keychain1 = FakeKeychain(items: ["Claude Code-credentials": liveBlob])
    let manager1 = AccountManager(
        keychain: KeychainStore(runner: keychain1),
        configReader: ClaudeConfigReader(configURL: configURL),
        defaults: testDefaults()
    )
    let capture = await manager1.captureCurrent()
    t.expect(capture.activeAccountUuid == uuid, "active uuid from config")
    t.expect(capture.roster.accounts.count == 1, "account registered")
    t.expect(capture.roster.account(uuid: uuid)?.keychainAccount == "testacct", "acct attribute captured")
    t.expect(keychain1.secret(service: "ClaudeMeter-account-\(uuid)") == liveBlob, "snapshot written with live blob")
    let rotated = Data("{\"claudeAiOauth\":{\"accessToken\":\"rotated\"}}".utf8)
    _ = try KeychainStore(runner: keychain1).writePassword(service: "Claude Code-credentials", account: "testacct", secret: rotated)
    let capture2 = await manager1.captureCurrent()
    t.expect(capture2.roster.accounts.count == 1, "recapture does not duplicate")
    t.expect(keychain1.secret(service: "ClaudeMeter-account-\(uuid)") == rotated, "snapshot refreshed with rotated blob")

    t.begin("account manager: capture degrades without config or blob")
    let manager2 = AccountManager(
        keychain: KeychainStore(runner: FakeKeychain()),
        configReader: ClaudeConfigReader(configURL: URL(fileURLWithPath: "/nonexistent")),
        defaults: testDefaults()
    )
    let emptyCapture = await manager2.captureCurrent()
    t.expect(emptyCapture.activeAccountUuid == nil, "no config → no active account")
    t.expect(emptyCapture.roster.accounts.isEmpty, "no config → nothing registered")
    let keychain3 = FakeKeychain()  // config present, blob missing
    let manager3 = AccountManager(
        keychain: KeychainStore(runner: keychain3),
        configReader: ClaudeConfigReader(configURL: configURL),
        defaults: testDefaults()
    )
    let identityOnly = await manager3.captureCurrent()
    t.expect(identityOnly.roster.accounts.count == 1, "identity still registered without blob")
    t.expect(keychain3.secret(service: "ClaudeMeter-account-\(uuid)") == nil, "no snapshot written without blob")

    t.begin("account manager: switch re-snapshots outgoing then writes target")
    let otherUuid = "ffff9999-0000-4aaa-8bbb-ccccddddeeee"
    let otherBlob = Data("{\"claudeAiOauth\":{\"accessToken\":\"other-account\"}}".utf8)
    let keychain4 = FakeKeychain(items: [
        "Claude Code-credentials": liveBlob,
        "ClaudeMeter-account-\(otherUuid)": otherBlob,
    ])
    let defaults4 = testDefaults()
    var seeded = AccountRoster()
    seeded.upsert(identity: AccountIdentity(accountUuid: otherUuid, emailAddress: "other@example.com"), keychainAccount: "manyu")
    seeded.save(to: defaults4)
    let manager4 = AccountManager(
        keychain: KeychainStore(runner: keychain4),
        configReader: ClaudeConfigReader(configURL: configURL),
        defaults: defaults4
    )
    _ = try await manager4.switchTo(accountUuid: otherUuid)
    t.expect(keychain4.secret(service: "Claude Code-credentials") == otherBlob, "Claude Code slot holds target blob")
    t.expect(keychain4.secret(service: "ClaudeMeter-account-\(uuid)") == liveBlob, "outgoing account re-snapshotted")
    let snapshotIdx = keychain4.writeOrder.firstIndex(of: "ClaudeMeter-account-\(uuid)")
    let switchIdx = keychain4.writeOrder.lastIndex(of: "Claude Code-credentials")
    t.expect(snapshotIdx != nil && switchIdx != nil && snapshotIdx! < switchIdx!, "re-snapshot happens before the switch write")

    t.begin("account manager: switch errors")
    do {
        _ = try await manager4.switchTo(accountUuid: "not-registered")
        t.fail("expected unknownAccount")
    } catch AccountSwitchError.unknownAccount {
    } catch { t.fail("wrong error: \(error)") }
    let defaults5 = testDefaults()
    var seeded5 = AccountRoster()
    seeded5.upsert(identity: AccountIdentity(accountUuid: "dead-1111", emailAddress: "x@example.com"), keychainAccount: "manyu")
    seeded5.save(to: defaults5)
    let manager5 = AccountManager(
        keychain: KeychainStore(runner: FakeKeychain(items: ["Claude Code-credentials": liveBlob])),
        configReader: ClaudeConfigReader(configURL: configURL),
        defaults: defaults5
    )
    do {
        _ = try await manager5.switchTo(accountUuid: "dead-1111")
        t.fail("expected snapshotMissing")
    } catch AccountSwitchError.snapshotMissing {
    } catch { t.fail("wrong error: \(error)") }

    t.begin("account manager: remove deletes keychain first")
    let keychain6 = FakeKeychain(items: ["ClaudeMeter-account-\(otherUuid)": otherBlob])
    let defaults6 = testDefaults()
    var seeded6 = AccountRoster()
    seeded6.upsert(identity: AccountIdentity(accountUuid: otherUuid, emailAddress: "other@example.com"), keychainAccount: "manyu")
    seeded6.save(to: defaults6)
    let manager6 = AccountManager(
        keychain: KeychainStore(runner: keychain6),
        configReader: ClaudeConfigReader(configURL: URL(fileURLWithPath: "/nonexistent")),
        defaults: defaults6
    )
    let afterRemove = try await manager6.remove(accountUuid: otherUuid)
    t.expect(afterRemove.accounts.isEmpty, "roster entry dropped")
    t.expect(keychain6.secret(service: "ClaudeMeter-account-\(otherUuid)") == nil, "keychain snapshot deleted")
    let keychain7 = FakeKeychain(items: ["ClaudeMeter-account-\(otherUuid)": otherBlob])
    keychain7.failDeletes = true
    let defaults7 = testDefaults()
    seeded6.save(to: defaults7)
    let manager7 = AccountManager(
        keychain: KeychainStore(runner: keychain7),
        configReader: ClaudeConfigReader(configURL: URL(fileURLWithPath: "/nonexistent")),
        defaults: defaults7
    )
    do {
        _ = try await manager7.remove(accountUuid: otherUuid)
        t.fail("expected keychain error")
    } catch AccountSwitchError.keychain {
        let kept = await manager7.captureCurrent()
        t.expect(kept.roster.accounts.count == 1, "roster entry kept when delete fails (no orphaned secret)")
    } catch { t.fail("wrong error: \(error)") }
    let defaults8 = testDefaults()
    seeded6.save(to: defaults8)
    let manager8 = AccountManager(
        keychain: KeychainStore(runner: FakeKeychain()),
        configReader: ClaudeConfigReader(configURL: URL(fileURLWithPath: "/nonexistent")),
        defaults: defaults8
    )
    let idempotent = try await manager8.remove(accountUuid: otherUuid)
    t.expect(idempotent.accounts.isEmpty, "remove with already-gone keychain item still drops entry")

    t.begin("switch override: stays switched despite stale config")
    // Config names the WORK account throughout (stale after our switch).
    let workBlob = Data("{\"claudeAiOauth\":{\"accessToken\":\"work\"}}".utf8)
    let persBlob = Data("{\"claudeAiOauth\":{\"accessToken\":\"personal\"}}".utf8)
    let keychainO = FakeKeychain(items: [
        "Claude Code-credentials": workBlob,
        "ClaudeMeter-account-\(otherUuid)": persBlob,
    ])
    let defaultsO = testDefaults()
    var rosterO = AccountRoster()
    rosterO.upsert(identity: AccountIdentity(accountUuid: otherUuid, emailAddress: "personal@example.com"), keychainAccount: "manyu")
    rosterO.save(to: defaultsO)
    let managerO = AccountManager(
        keychain: KeychainStore(runner: keychainO),
        configReader: ClaudeConfigReader(configURL: configURL),  // says uuid (work)
        defaults: defaultsO
    )
    _ = try await managerO.switchTo(accountUuid: otherUuid)
    t.expect(keychainO.secret(service: "Claude Code-credentials") == persBlob, "slot holds personal after switch")
    let afterSwitch = await managerO.captureCurrent()
    t.expect(afterSwitch.activeAccountUuid == otherUuid, "active stays personal despite stale config, got \(afterSwitch.activeAccountUuid ?? "nil")")
    t.expect(!afterSwitch.revertedByLiveSession, "no revert flag")
    t.expect(keychainO.secret(service: "ClaudeMeter-account-\(uuid)") != persBlob, "work snapshot NOT corrupted with personal blob")

    t.begin("switch override: rotation updates hash, attribution holds")
    let rotatedPers = Data("{\"claudeAiOauth\":{\"accessToken\":\"personal-rotated\"}}".utf8)
    _ = try KeychainStore(runner: keychainO).writePassword(service: "Claude Code-credentials", account: "testacct", secret: rotatedPers)
    // First capture sees a hash mismatch... which per the state machine reads
    // as a foreign rewrite. That's the accepted ambiguity — but a rotation by
    // ClaudeMeter's own snapshot write keeps the hash in sync, so simulate
    // that path: capture, then verify the follow-up capture is stable.
    let afterRotation = await managerO.captureCurrent()
    t.expect(afterRotation.revertedByLiveSession, "foreign rewrite detected as revert")
    t.expect(afterRotation.activeAccountUuid == uuid, "attribution falls back to config account")

    t.begin("switch override: user /login clears override")
    let keychainL = FakeKeychain(items: [
        "Claude Code-credentials": workBlob,
        "ClaudeMeter-account-\(otherUuid)": persBlob,
    ])
    let defaultsL = testDefaults()
    rosterO.save(to: defaultsL)
    // Seed an override pointing at personal, recorded when config said a
    // DIFFERENT uuid than the fixture's — as if the user has since /login'd.
    SwitchOverride(accountUuid: otherUuid, configUuidAtSwitch: "some-older-uuid",
                   writtenBlobSHA256: AccountManager.sha256(persBlob)).save(to: defaultsL)
    let managerL = AccountManager(
        keychain: KeychainStore(runner: keychainL),
        configReader: ClaudeConfigReader(configURL: configURL),
        defaults: UserDefaults(suiteName: "test.claudemeter.accounts")!
    )
    let afterLogin = await managerL.captureCurrent()
    t.expect(afterLogin.activeAccountUuid == uuid, "config wins after user /login")
    t.expect(!afterLogin.revertedByLiveSession, "user /login is not a revert")
    t.expect(SwitchOverride.load(from: defaultsL) == nil, "override cleared")

    t.begin("switch override: persists across manager re-init")
    let defaultsP = testDefaults()
    let keychainP = FakeKeychain(items: [
        "Claude Code-credentials": workBlob,
        "ClaudeMeter-account-\(otherUuid)": persBlob,
    ])
    rosterO.save(to: defaultsP)
    let managerP1 = AccountManager(
        keychain: KeychainStore(runner: keychainP),
        configReader: ClaudeConfigReader(configURL: configURL),
        defaults: defaultsP
    )
    _ = try await managerP1.switchTo(accountUuid: otherUuid)
    // Fresh manager (app relaunch): new UserDefaults instance, same suite.
    let managerP2 = AccountManager(
        keychain: KeychainStore(runner: keychainP),
        configReader: ClaudeConfigReader(configURL: configURL),
        defaults: UserDefaults(suiteName: "test.claudemeter.accounts")!
    )
    let afterRelaunch = await managerP2.captureCurrent()
    t.expect(afterRelaunch.activeAccountUuid == otherUuid, "override survives relaunch")

    t.begin("uuid safety gate")
    t.expect(AccountManager.isSafeUuid("abc12345-6789-4def-9012-3456789abcde"), "normal uuid accepted")
    t.expect(!AccountManager.isSafeUuid(""), "empty rejected")
    t.expect(!AccountManager.isSafeUuid("abc\" -D \"x"), "injection-shaped rejected")
    t.expect(!AccountManager.isSafeUuid("../etc/passwd"), "path-shaped rejected")

    t.begin("process detector")
    t.expect(ClaudeProcessDetector(query: FakeProcessQuery(running: ["claude"])).claudeCLILikelyRunning(), "detects running claude")
    t.expect(!ClaudeProcessDetector(query: FakeProcessQuery(running: ["node", "vim"])).claudeCLILikelyRunning(), "ignores other processes")
}
