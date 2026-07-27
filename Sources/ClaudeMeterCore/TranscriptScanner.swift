import Foundation

// MARK: - Activity signal

/// Activity signal from Claude Code's local transcripts, used to pick the poll
/// cadence: recent JSONL writes mean a session is in progress.
public enum TranscriptActivity {
    public static var defaultProjectsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects")
    }

    /// Most recent modification date among all project transcript files.
    public static func lastActivity(projectsDir: URL = defaultProjectsDir) -> Date? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: projectsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        var latest: Date?
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let date, date > (latest ?? .distantPast) {
                latest = date
            }
        }
        return latest
    }
}

// MARK: - Today summary model

public struct ModelUsage: Sendable, Equatable, Identifiable {
    public let model: String
    public var inputTokens = 0
    public var outputTokens = 0
    public var cacheReadTokens = 0
    public var cacheWrite5mTokens = 0
    public var cacheWrite1hTokens = 0

    public var id: String { model }
    public var cacheTokens: Int { cacheReadTokens + cacheWrite5mTokens + cacheWrite1hTokens }
    public var totalTokens: Int { inputTokens + outputTokens + cacheTokens }

    public init(model: String) {
        self.model = model
    }

    /// "claude-sonnet-4-5-20250929" → "Sonnet 4.5", "claude-fable-5" → "Fable 5".
    public var shortName: String {
        var tokens = model.split(separator: "-").map(String.init)
        if tokens.first == "claude" { tokens.removeFirst() }
        var familyWords: [String] = []
        var versionParts: [String] = []
        for token in tokens {
            if token.allSatisfy(\.isNumber) {
                if token.count >= 8 { continue }  // date suffix
                versionParts.append(token)
            } else {
                familyWords.append(token.capitalized)
            }
        }
        let family = familyWords.joined(separator: " ")
        let version = versionParts.joined(separator: ".")
        switch (family.isEmpty, version.isEmpty) {
        case (false, false): return "\(family) \(version)"
        case (false, true): return family
        default: return model
        }
    }
}

public struct TodaySummary: Sendable, Equatable {
    /// Sorted by total tokens, descending.
    public let byModel: [ModelUsage]
    public let generatedAt: Date

    public var isEmpty: Bool { byModel.isEmpty }

    public init(byModel: [ModelUsage], generatedAt: Date) {
        self.byModel = byModel
        self.generatedAt = generatedAt
    }
}

// MARK: - Scanner

/// Scans today's Claude Code transcripts for per-model token usage.
/// Files are re-parsed only when (mtime, size) changed since the last scan.
public actor TranscriptScanner {
    private let projectsDir: URL

    private struct FileEntry {
        let mtime: Date
        let size: Int
        let perModel: [String: ModelUsage]
    }

    private var fileCache: [String: FileEntry] = [:]

    public init(projectsDir: URL = TranscriptActivity.defaultProjectsDir) {
        self.projectsDir = projectsDir
    }

    public func todaySummary(now: Date = Date()) -> TodaySummary {
        let startOfDay = Calendar.current.startOfDay(for: now)
        let fm = FileManager.default
        var totals: [String: ModelUsage] = [:]
        var newCache: [String: FileEntry] = [:]

        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        if let enumerator = fm.enumerator(at: projectsDir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      let mtime = values.contentModificationDate,
                      let size = values.fileSize,
                      mtime >= startOfDay else { continue }

                let path = url.path
                let entry: FileEntry
                if let cached = fileCache[path], cached.mtime == mtime, cached.size == size {
                    entry = cached
                } else {
                    entry = FileEntry(mtime: mtime, size: size, perModel: Self.parse(fileAt: url, since: startOfDay))
                }
                newCache[path] = entry
                for (model, usage) in entry.perModel {
                    var merged = totals[model] ?? ModelUsage(model: model)
                    merged.inputTokens += usage.inputTokens
                    merged.outputTokens += usage.outputTokens
                    merged.cacheReadTokens += usage.cacheReadTokens
                    merged.cacheWrite5mTokens += usage.cacheWrite5mTokens
                    merged.cacheWrite1hTokens += usage.cacheWrite1hTokens
                    totals[model] = merged
                }
            }
        }

        fileCache = newCache
        let sorted = totals.values.sorted { $0.totalTokens > $1.totalTokens }
        return TodaySummary(byModel: sorted, generatedAt: now)
    }

    /// Streaming updates repeat a message id with cumulative usage — the last
    /// occurrence per id wins. Malformed lines are skipped.
    private static func parse(fileAt url: URL, since startOfDay: Date) -> [String: ModelUsage] {
        guard let data = try? Data(contentsOf: url) else { return [:] }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        func parseDate(_ string: String) -> Date? {
            fractional.date(from: string) ?? plain.date(from: string)
        }

        struct Entry {
            let model: String
            let input, output, cacheRead, cacheWrite5m, cacheWrite1h: Int
        }
        var byID: [String: Entry] = [:]
        var anonymous: [Entry] = []

        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  obj["type"] as? String == "assistant",
                  obj["isApiErrorMessage"] as? Bool != true,
                  let message = obj["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any] else { continue }

            let model = message["model"] as? String ?? "unknown"
            if model.hasPrefix("<") { continue }  // "<synthetic>"

            if let timestamp = obj["timestamp"] as? String {
                guard let date = parseDate(timestamp), date >= startOfDay else { continue }
            }

            var write5m = 0
            var write1h = 0
            if let detail = usage["cache_creation"] as? [String: Any] {
                write5m = detail["ephemeral_5m_input_tokens"] as? Int ?? 0
                write1h = detail["ephemeral_1h_input_tokens"] as? Int ?? 0
            } else {
                write5m = usage["cache_creation_input_tokens"] as? Int ?? 0
            }

            let entry = Entry(
                model: model,
                input: usage["input_tokens"] as? Int ?? 0,
                output: usage["output_tokens"] as? Int ?? 0,
                cacheRead: usage["cache_read_input_tokens"] as? Int ?? 0,
                cacheWrite5m: write5m,
                cacheWrite1h: write1h
            )
            if let id = (message["id"] as? String) ?? (obj["uuid"] as? String) {
                byID[id] = entry
            } else {
                anonymous.append(entry)
            }
        }

        var perModel: [String: ModelUsage] = [:]
        for entry in Array(byID.values) + anonymous {
            var usage = perModel[entry.model] ?? ModelUsage(model: entry.model)
            usage.inputTokens += entry.input
            usage.outputTokens += entry.output
            usage.cacheReadTokens += entry.cacheRead
            usage.cacheWrite5mTokens += entry.cacheWrite5m
            usage.cacheWrite1hTokens += entry.cacheWrite1h
            perModel[entry.model] = usage
        }
        return perModel
    }
}
