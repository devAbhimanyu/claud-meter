import Foundation

// MARK: - Identity (from ~/.claude.json)

/// The logged-in Claude account as Claude Code records it in ~/.claude.json
/// under "oauthAccount". Identity only — never any token material.
public struct AccountIdentity: Codable, Sendable, Equatable {
    public let accountUuid: String
    public let emailAddress: String
    public let displayName: String?
    public let organizationName: String?

    public init(accountUuid: String, emailAddress: String, displayName: String? = nil, organizationName: String? = nil) {
        self.accountUuid = accountUuid
        self.emailAddress = emailAddress
        self.displayName = displayName
        self.organizationName = organizationName
    }
}

/// Reads the oauthAccount block out of ~/.claude.json. The file is large
/// (project histories live in it) but JSONDecoder skips unknown keys, so a
/// one-key wrapper decode is all that's needed. Read-only: this file is
/// deliberately never written (racing Claude Code's own rewrites could lose
/// its state) — see docs/adr/0002.
public struct ClaudeConfigReader: Sendable {
    public static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude.json")
    }

    private let configURL: URL

    public init(configURL: URL = ClaudeConfigReader.defaultConfigURL) {
        self.configURL = configURL
    }

    public func currentIdentity() -> AccountIdentity? {
        struct Wrapper: Decodable { let oauthAccount: AccountIdentity? }
        guard let data = try? Data(contentsOf: configURL),
              let wrapper = try? JSONDecoder().decode(Wrapper.self, from: data) else {
            return nil
        }
        return wrapper.oauthAccount
    }
}

// MARK: - Roster (non-secret metadata; persisted in UserDefaults)

/// Last-known usage for one limit, frozen at the moment the account was last
/// active. No secrets ever enter these types — credential snapshots live only
/// in the keychain.
public struct StoredLimit: Codable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let percent: Double

    public init(id: String, displayName: String, percent: Double) {
        self.id = id
        self.displayName = displayName
        self.percent = percent
    }
}

public struct KnownAccount: Codable, Sendable, Equatable, Identifiable {
    public var identity: AccountIdentity
    /// The Claude Code keychain item's acct attribute at capture time, so a
    /// switch writes back exactly the identity Claude Code created.
    public var keychainAccount: String
    public var lastKnownLimits: [StoredLimit]
    /// When the credential snapshot (and lastKnownLimits) were last refreshed.
    public var lastSnapshotAt: Date
    public var addedAt: Date

    public var id: String { identity.accountUuid }

    public var label: String { identity.displayName ?? identity.emailAddress }
}

public struct AccountRoster: Codable, Sendable, Equatable {
    public private(set) var accounts: [KnownAccount]

    private static let defaultsKey = "accounts.v1"

    public init(accounts: [KnownAccount] = []) {
        self.accounts = accounts
    }

    public func account(uuid: String) -> KnownAccount? {
        accounts.first { $0.id == uuid }
    }

    /// Registers a newly seen account or refreshes a known one's identity and
    /// snapshot timestamp. Order is stable (by addedAt).
    public mutating func upsert(identity: AccountIdentity, keychainAccount: String, now: Date = Date()) {
        if let index = accounts.firstIndex(where: { $0.id == identity.accountUuid }) {
            accounts[index].identity = identity
            accounts[index].keychainAccount = keychainAccount
            accounts[index].lastSnapshotAt = now
        } else {
            accounts.append(KnownAccount(
                identity: identity,
                keychainAccount: keychainAccount,
                lastKnownLimits: [],
                lastSnapshotAt: now,
                addedAt: now
            ))
        }
    }

    public mutating func recordUsage(_ snapshot: UsageSnapshot, for accountUuid: String) {
        guard let index = accounts.firstIndex(where: { $0.id == accountUuid }) else { return }
        accounts[index].lastKnownLimits = snapshot.limits.map {
            StoredLimit(id: $0.id, displayName: $0.displayName, percent: $0.percent)
        }
        accounts[index].lastSnapshotAt = snapshot.fetchedAt
    }

    public mutating func remove(accountUuid: String) {
        accounts.removeAll { $0.id == accountUuid }
    }

    public static func load(from defaults: UserDefaults = .standard) -> AccountRoster {
        guard let data = defaults.data(forKey: defaultsKey),
              let roster = try? JSONDecoder().decode(AccountRoster.self, from: data) else {
            return AccountRoster()
        }
        return roster
    }

    public func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

// MARK: - Manager

public enum AccountSwitchError: Error, Sendable, Equatable {
    case unknownAccount
    /// The roster knows the account but its keychain snapshot is gone
    /// (e.g. deleted in Keychain Access) — sign into it once to re-capture.
    case snapshotMissing
    case keychain(String)
    case writeVerificationFailed
}

/// Owns account capture, credential-snapshot storage, and switching.
///
/// Snapshots are the ENTIRE raw "Claude Code-credentials" blob, stored as
/// opaque bytes under "ClaudeMeter-account-<accountUuid>". They are never
/// parsed and their refresh tokens are never exercised — switching only puts
/// bytes back where Claude Code looks for them; Claude Code does its own
/// refreshing from there.
public actor AccountManager {
    public struct CaptureResult: Sendable {
        public let roster: AccountRoster
        public let activeAccountUuid: String?
    }

    /// The single credential slot Claude Code reads.
    public static let claudeCodeService = "Claude Code-credentials"

    public static func snapshotService(for accountUuid: String) -> String {
        "ClaudeMeter-account-\(accountUuid)"
    }

    private let keychain: KeychainStore
    private let configReader: ClaudeConfigReader
    private let defaults: UserDefaults
    private var roster: AccountRoster

    public init(
        keychain: KeychainStore = KeychainStore(),
        configReader: ClaudeConfigReader = ClaudeConfigReader(),
        defaults: UserDefaults = .standard
    ) {
        self.keychain = keychain
        self.configReader = configReader
        self.defaults = defaults
        self.roster = AccountRoster.load(from: defaults)
    }

    /// Per-poll auto-capture: whoever ~/.claude.json says is logged in gets
    /// registered (or identity-refreshed) and their snapshot rewritten with
    /// the live blob, so the stored copy always carries the newest rotated
    /// tokens. Every failure degrades to a roster-only result — capture must
    /// never break the poll.
    public func captureCurrent() -> CaptureResult {
        guard let identity = configReader.currentIdentity(),
              Self.isSafeUuid(identity.accountUuid) else {
            return CaptureResult(roster: roster, activeAccountUuid: nil)
        }
        // Read the live blob; on failure still register the identity so the
        // roster reflects reality (the snapshot write is just skipped).
        let blob = try? keychain.readPassword(service: Self.claudeCodeService)
        // The acct attribute Claude Code created, so switches restore the item
        // exactly; falls back to the login user if the attribute read fails.
        let acct = (try? keychain.accountAttribute(service: Self.claudeCodeService)) ?? nil
        // NOTE: a /login between the identity read and the blob read could
        // pair them wrongly for one tick; the next poll re-captures.
        roster.upsert(identity: identity, keychainAccount: acct ?? NSUserName(), now: Date())
        if let blob {
            try? keychain.writePassword(
                service: Self.snapshotService(for: identity.accountUuid),
                account: identity.accountUuid,
                label: "ClaudeMeter snapshot (\(identity.emailAddress))",
                secret: blob
            )
        }
        roster.save(to: defaults)
        return CaptureResult(roster: roster, activeAccountUuid: identity.accountUuid)
    }

    /// Attributes a successful usage fetch to the active account.
    public func recordUsage(_ snapshot: UsageSnapshot, for accountUuid: String) -> AccountRoster {
        roster.recordUsage(snapshot, for: accountUuid)
        roster.save(to: defaults)
        return roster
    }

    /// The switch. Re-snapshots the outgoing account first (its live blob has
    /// the freshest rotated tokens), then writes the target's stored snapshot
    /// into the Claude Code slot with read-back verification.
    public func switchTo(accountUuid: String) throws -> AccountRoster {
        guard let target = roster.account(uuid: accountUuid) else {
            throw AccountSwitchError.unknownAccount
        }
        _ = captureCurrent()

        let snapshot: Data
        do {
            snapshot = try keychain.readPassword(
                service: Self.snapshotService(for: accountUuid),
                account: accountUuid
            )
        } catch KeychainStoreError.itemNotFound {
            throw AccountSwitchError.snapshotMissing
        } catch {
            throw AccountSwitchError.keychain(String(describing: error))
        }

        do {
            try keychain.writePassword(
                service: Self.claudeCodeService,
                account: target.keychainAccount,
                secret: snapshot
            )
        } catch KeychainStoreError.writeVerificationFailed {
            throw AccountSwitchError.writeVerificationFailed
        } catch {
            throw AccountSwitchError.keychain(String(describing: error))
        }
        return roster
    }

    /// Removes an account: keychain snapshot first, roster entry second, so a
    /// failed delete never orphans a stored secret. Deleting the ACTIVE
    /// account is the caller's responsibility to prevent (the UI disables it).
    public func remove(accountUuid: String) throws -> AccountRoster {
        do {
            try keychain.deletePassword(
                service: Self.snapshotService(for: accountUuid),
                account: accountUuid
            )
        } catch KeychainStoreError.itemNotFound {
            // Already gone — removing the roster entry is still correct.
        } catch {
            throw AccountSwitchError.keychain(String(describing: error))
        }
        roster.remove(accountUuid: accountUuid)
        roster.save(to: defaults)
        return roster
    }

    /// UUIDs are interpolated into keychain service names and interactive
    /// commands; anything outside hex-and-dashes is rejected outright.
    public static func isSafeUuid(_ uuid: String) -> Bool {
        !uuid.isEmpty && uuid.allSatisfy { $0.isHexDigit || $0 == "-" }
    }
}
