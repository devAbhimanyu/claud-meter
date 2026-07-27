import Foundation

// MARK: - Model

public struct LimitStatus: Sendable, Equatable, Identifiable {
    /// Raw kind from the API ("session", "weekly_all", "weekly_scoped", legacy names, or future values).
    public let kind: String
    /// Model display name for scoped limits (e.g. "Fable"), nil otherwise.
    public let scopeModel: String?
    /// Utilization 0–100.
    public let percent: Double
    public let resetsAt: Date?

    public var id: String { scopeModel.map { "\(kind):\($0)" } ?? kind }

    public var displayName: String {
        switch kind {
        case "session", "five_hour": return "Session (5h)"
        case "weekly_all", "seven_day": return "Weekly (all models)"
        case "weekly_scoped": return "Weekly (\(scopeModel ?? "scoped"))"
        case "seven_day_opus": return "Weekly (Opus)"
        case "seven_day_sonnet": return "Weekly (Sonnet)"
        default: return kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

public struct UsageSnapshot: Sendable, Equatable {
    public let limits: [LimitStatus]
    public let fetchedAt: Date

    public var worst: LimitStatus? { limits.max { $0.percent < $1.percent } }
    public func limit(id: String) -> LimitStatus? { limits.first { $0.id == id } }
}

// MARK: - Decoding

public enum UsageDecoding {
    private struct Response: Decodable {
        struct APILimit: Decodable {
            struct Scope: Decodable {
                struct Model: Decodable { let displayName: String? }
                let model: Model?
            }
            let kind: String?
            let percent: Double?
            let resetsAt: String?
            let scope: Scope?
        }
        struct LegacyBlock: Decodable {
            let utilization: Double?
            let resetsAt: String?
        }
        let limits: [APILimit]?
        let fiveHour: LegacyBlock?
        let sevenDay: LegacyBlock?
        let sevenDayOpus: LegacyBlock?
        let sevenDaySonnet: LegacyBlock?
    }

    public static func snapshot(fromJSON data: Data, now: Date = Date()) throws -> UsageSnapshot {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let response = try decoder.decode(Response.self, from: data)

        var limits: [LimitStatus] = (response.limits ?? []).compactMap { entry in
            guard let kind = entry.kind, let percent = entry.percent else { return nil }
            return LimitStatus(
                kind: kind,
                scopeModel: entry.scope?.model?.displayName,
                percent: percent,
                resetsAt: parseISO8601(entry.resetsAt)
            )
        }

        if limits.isEmpty {
            let legacy: [(String, Response.LegacyBlock?)] = [
                ("session", response.fiveHour),
                ("weekly_all", response.sevenDay),
                ("seven_day_opus", response.sevenDayOpus),
                ("seven_day_sonnet", response.sevenDaySonnet),
            ]
            limits = legacy.compactMap { kind, block in
                guard let block, let utilization = block.utilization else { return nil }
                return LimitStatus(
                    kind: kind,
                    scopeModel: nil,
                    percent: utilization,
                    resetsAt: parseISO8601(block.resetsAt)
                )
            }
        }

        return UsageSnapshot(limits: limits, fetchedAt: now)
    }

    /// The API emits 6-digit fractional seconds ("…T11:40:00.291692+00:00"), which some
    /// ISO8601DateFormatter configurations reject — fall back to stripping the fraction.
    public static func parseISO8601(_ string: String?) -> Date? {
        guard let string else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: string) { return date }
        if let range = string.range(of: #"\.\d+"#, options: .regularExpression) {
            return plain.date(from: string.replacingCharacters(in: range, with: ""))
        }
        return nil
    }
}

// MARK: - Keychain token

public struct OAuthToken: Sendable {
    public let accessToken: String
    public let expiresAt: Date?

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }
}

public enum UsageFetchError: Error, Sendable, Equatable {
    /// Keychain item missing/denied — Claude Code not signed in, or access not allowed.
    case keychainUnavailable(String)
    case tokenParseFailed
    /// 401 even after re-reading the token — Claude Code needs to be used once to refresh it.
    case unauthorized
    case http(Int)
    case network(String)
    case decodeFailed(String)
}

public struct KeychainTokenProvider: Sendable {
    public init() {}

    /// Reads Claude Code's OAuth credentials via /usr/bin/security rather than
    /// SecItemCopyMatching: the ad-hoc re-sign on every rebuild would otherwise
    /// re-trigger the Keychain consent prompt, while Apple-signed `security`
    /// keeps its "Always Allow" grant.
    public func readToken() throws -> OAuthToken {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw UsageFetchError.keychainUnavailable(error.localizedDescription)
        }
        process.waitUntilExit()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            let message = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw UsageFetchError.keychainUnavailable(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        struct Credentials: Decodable {
            struct OAuth: Decodable {
                let accessToken: String
                let expiresAt: Double?
            }
            let claudeAiOauth: OAuth
        }
        guard let credentials = try? JSONDecoder().decode(Credentials.self, from: output) else {
            throw UsageFetchError.tokenParseFailed
        }
        return OAuthToken(
            accessToken: credentials.claudeAiOauth.accessToken,
            expiresAt: credentials.claudeAiOauth.expiresAt.map { Date(timeIntervalSince1970: $0 / 1000) }
        )
    }
}

// MARK: - Fetcher

public actor UsageFetcher {
    private let tokenProvider = KeychainTokenProvider()
    private var cachedToken: OAuthToken?

    private static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    public init() {}

    /// After an account switch the cached token belongs to the OLD account and
    /// would silently report its usage until expiry — drop it so the next fetch
    /// re-reads the keychain.
    public func invalidateCachedToken() {
        cachedToken = nil
    }

    public func fetch() async throws -> UsageSnapshot {
        if cachedToken == nil || cachedToken?.isExpired == true {
            cachedToken = try tokenProvider.readToken()
        }
        do {
            return try await request(token: cachedToken!)
        } catch UsageFetchError.unauthorized {
            // Claude Code may have rotated the token since we cached it — re-read once.
            cachedToken = try tokenProvider.readToken()
            return try await request(token: cachedToken!)
        }
    }

    private func request(token: OAuthToken) async throws -> UsageSnapshot {
        var request = URLRequest(url: Self.endpoint)
        request.timeoutInterval = 15
        request.setValue("Bearer \(token.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw UsageFetchError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw UsageFetchError.network("non-HTTP response")
        }
        switch http.statusCode {
        case 200:
            do {
                return try UsageDecoding.snapshot(fromJSON: data)
            } catch {
                throw UsageFetchError.decodeFailed(String(describing: error))
            }
        case 401, 403:
            throw UsageFetchError.unauthorized
        default:
            throw UsageFetchError.http(http.statusCode)
        }
    }
}
