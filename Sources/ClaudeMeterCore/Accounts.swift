import CryptoKit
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

    /// Registers a newly seen account or refreshes a known one's identity.
    /// Order is stable (by addedAt). lastSnapshotAt is only advanced by
    /// touchSnapshot/recordUsage — an identity refresh is not a snapshot.
    public mutating func upsert(identity: AccountIdentity, keychainAccount: String, now: Date = Date()) {
        if let index = accounts.firstIndex(where: { $0.id == identity.accountUuid }) {
            accounts[index].identity = identity
            accounts[index].keychainAccount = keychainAccount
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

    /// Marks an account's credential snapshot as freshly captured.
    public mutating func touchSnapshot(accountUuid: String, now: Date = Date()) {
        guard let index = accounts.firstIndex(where: { $0.id == accountUuid }) else { return }
        accounts[index].lastSnapshotAt = now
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

// MARK: - Switch override

/// Set after a ClaudeMeter-initiated switch. ~/.claude.json still names the
/// OLD account until the user's next /login (we never write that file), so
/// without this record the next capture would mis-attribute the slot blob to
/// the stale config identity — flipping the active account back and writing
/// the new account's credentials into the old account's snapshot.
/// Non-secret (uuid + a hash), persisted with the roster in UserDefaults.
public struct SwitchOverride: Codable, Sendable, Equatable {
    /// Who we switched TO.
    public let accountUuid: String
    /// oauthAccount uuid at switch time — the known-stale config identity.
    public let configUuidAtSwitch: String
    /// SHA-256 of the blob we wrote into the slot; blob stays opaque.
    public var writtenBlobSHA256: String

    public init(accountUuid: String, configUuidAtSwitch: String, writtenBlobSHA256: String) {
        self.accountUuid = accountUuid
        self.configUuidAtSwitch = configUuidAtSwitch
        self.writtenBlobSHA256 = writtenBlobSHA256
    }

    static let defaultsKey = "switchOverride.v1"

    public static func load(from defaults: UserDefaults) -> SwitchOverride? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(SwitchOverride.self, from: data)
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    public static func clear(in defaults: UserDefaults) {
        defaults.removeObject(forKey: defaultsKey)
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
        /// True when a ClaudeMeter switch was undone by another process
        /// rewriting the slot (in practice: a running claude session
        /// restoring its in-memory token). The UI should say so.
        public var revertedByLiveSession = false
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
    private var override: SwitchOverride?

    public init(
        keychain: KeychainStore = KeychainStore(),
        configReader: ClaudeConfigReader = ClaudeConfigReader(),
        defaults: UserDefaults = .standard
    ) {
        self.keychain = keychain
        self.configReader = configReader
        self.defaults = defaults
        self.roster = AccountRoster.load(from: defaults)
        self.override = SwitchOverride.load(from: defaults)
    }

    /// Per-poll auto-capture: the active account gets registered (or
    /// identity-refreshed) and its snapshot rewritten with the live blob, so
    /// the stored copy always carries the newest rotated tokens. Every failure
    /// degrades to a roster-only result — capture must never break the poll.
    ///
    /// Attribution: normally ~/.claude.json's oauthAccount names the active
    /// account, but after a ClaudeMeter switch that file is stale until the
    /// user's next /login — the SwitchOverride state machine below decides
    /// who the slot blob actually belongs to. Mis-attributing here would both
    /// flip the UI back and corrupt the stale account's snapshot.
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

        var activeUuid = identity.accountUuid
        var reverted = false
        if let current = override {
            if identity.accountUuid != current.configUuidAtSwitch {
                // The user ran /login; Claude Code refreshed its config.
                // Config is trustworthy again.
                clearOverride()
            } else if let blob, Self.sha256(blob) == current.writtenBlobSHA256 {
                // Our switch is intact — the slot still holds what we wrote.
                activeUuid = current.accountUuid
            } else if blob != nil {
                // Config unchanged but the slot changed: another process
                // rewrote it. The switched-to account has no live session to
                // rotate its token, so this is a running session of the
                // config-named account restoring its in-memory credentials.
                clearOverride()
                reverted = true
            } else {
                // Blob unreadable this tick — keep the override, decide later.
                activeUuid = current.accountUuid
            }
        }

        if let blob, let active = roster.account(uuid: activeUuid) {
            let wrote = (try? keychain.writePassword(
                service: Self.snapshotService(for: activeUuid),
                account: activeUuid,
                label: "ClaudeMeter snapshot (\(active.identity.emailAddress))",
                secret: blob
            )) != nil
            if wrote {
                roster.touchSnapshot(accountUuid: activeUuid, now: Date())
                // A rotation while the override is live must update the hash,
                // or the next capture would misread it as a foreign rewrite.
                if var current = override, current.accountUuid == activeUuid {
                    current.writtenBlobSHA256 = Self.sha256(blob)
                    current.save(to: defaults)
                    override = current
                }
            }
        }
        roster.save(to: defaults)
        return CaptureResult(roster: roster, activeAccountUuid: activeUuid, revertedByLiveSession: reverted)
    }

    private func clearOverride() {
        override = nil
        SwitchOverride.clear(in: defaults)
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
        // Re-snapshot the outgoing account with its freshest tokens BEFORE the
        // override exists, so this capture still attributes the slot blob to
        // the outgoing (config-named or previously-overridden) account.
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

        // ~/.claude.json still names the old account until the user's next
        // /login; record who the slot now belongs to so captures don't flip
        // the switch back (and corrupt snapshots) — see SwitchOverride.
        let configUuid = configReader.currentIdentity()?.accountUuid ?? ""
        let newOverride = SwitchOverride(
            accountUuid: accountUuid,
            configUuidAtSwitch: configUuid,
            writtenBlobSHA256: Self.sha256(snapshot)
        )
        newOverride.save(to: defaults)
        override = newOverride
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
        if override?.accountUuid == accountUuid { clearOverride() }
        return roster
    }

    /// UUIDs are interpolated into keychain service names and interactive
    /// commands; anything outside hex-and-dashes is rejected outright.
    public static func isSafeUuid(_ uuid: String) -> Bool {
        !uuid.isEmpty && uuid.allSatisfy { $0.isHexDigit || $0 == "-" }
    }
}
