import Foundation
import ClaudeMeterCore

private func isoTimestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private func assistantLine(
    id: String, model: String, timestamp: Date,
    input: Int, output: Int, cacheRead: Int = 0, cacheDetail: (m5: Int, h1: Int)? = nil
) -> String {
    var usage: [String: Any] = [
        "input_tokens": input,
        "output_tokens": output,
        "cache_read_input_tokens": cacheRead,
    ]
    if let cacheDetail {
        usage["cache_creation"] = [
            "ephemeral_5m_input_tokens": cacheDetail.m5,
            "ephemeral_1h_input_tokens": cacheDetail.h1,
        ]
    }
    let object: [String: Any] = [
        "type": "assistant",
        "timestamp": isoTimestamp(timestamp),
        "message": ["id": id, "model": model, "usage": usage],
    ]
    let data = try! JSONSerialization.data(withJSONObject: object)
    return String(data: data, encoding: .utf8)!
}

func scannerTests(_ t: inout TestRun) async throws {
    t.begin("transcript scanner sums, dedupes, and filters")

    let root = FileManager.default.temporaryDirectory
        .appending(path: "claudemeter-tests-\(UUID().uuidString)/projects/-test-project")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent().deletingLastPathComponent()) }

    let now = Date()
    let yesterday = now.addingTimeInterval(-2 * 86400)
    var lines = [
        // Streaming duplicate: same message id, last occurrence wins.
        assistantLine(id: "msg_1", model: "claude-fable-5", timestamp: now, input: 10, output: 50),
        assistantLine(id: "msg_1", model: "claude-fable-5", timestamp: now, input: 10, output: 200, cacheRead: 1000),
        // Second model, with detailed cache-write buckets.
        assistantLine(id: "msg_2", model: "claude-haiku-4-5-20251001", timestamp: now,
                      input: 1000, output: 500, cacheDetail: (m5: 2000, h1: 3000)),
        // Excluded: yesterday, synthetic, user line, malformed.
        assistantLine(id: "msg_old", model: "claude-fable-5", timestamp: yesterday, input: 99999, output: 99999),
        assistantLine(id: "msg_synth", model: "<synthetic>", timestamp: now, input: 7, output: 7),
        #"{"type":"user","message":{"role":"user","content":"hi"}}"#,
        #"{"type":"assistant","message":{"model":"claude-fable-5""#,  // truncated JSON
    ]
    let file = root.appending(path: "session.jsonl")
    try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)

    let scanner = TranscriptScanner(projectsDir: root.deletingLastPathComponent())
    var summary = await scanner.todaySummary(now: now)

    t.expect(summary.byModel.count == 2, "two models counted, got \(summary.byModel.count)")
    let fable = summary.byModel.first { $0.model == "claude-fable-5" }
    t.expect(fable?.inputTokens == 10, "dedup keeps last input, got \(fable?.inputTokens ?? -1)")
    t.expect(fable?.outputTokens == 200, "dedup keeps last output, got \(fable?.outputTokens ?? -1)")
    t.expect(fable?.cacheReadTokens == 1000, "cache read counted")
    let haiku = summary.byModel.first { $0.model == "claude-haiku-4-5-20251001" }
    t.expect(haiku?.cacheWrite5mTokens == 2000, "5m cache write bucket")
    t.expect(haiku?.cacheWrite1hTokens == 3000, "1h cache write bucket")
    t.expect(summary.byModel.first?.model == "claude-haiku-4-5-20251001", "sorted by total tokens desc")

    t.begin("transcript scanner cache invalidates on append")
    lines.append(assistantLine(id: "msg_3", model: "claude-fable-5", timestamp: now, input: 5, output: 5))
    try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    summary = await scanner.todaySummary(now: now)
    let fable2 = summary.byModel.first { $0.model == "claude-fable-5" }
    t.expect(fable2?.outputTokens == 205, "rescan picks up appended line, got \(fable2?.outputTokens ?? -1)")

    t.begin("model short names")
    t.expect(ModelUsage(model: "claude-fable-5").shortName == "Fable 5", "fable short name")
    t.expect(ModelUsage(model: "claude-sonnet-4-5-20250929").shortName == "Sonnet 4.5", "dated sonnet short name")
    t.expect(ModelUsage(model: "claude-3-5-haiku-20241022").shortName == "Haiku 3.5", "legacy haiku short name")
    t.expect(ModelUsage(model: "claude-opus-4-8").shortName == "Opus 4.8", "opus short name")
}

func pricingTests(_ t: inout TestRun) {
    t.begin("pricing table matching")
    t.expect(Pricing.rates(for: "claude-fable-5")?.inputPerMTok == 10, "fable input rate")
    t.expect(Pricing.rates(for: "claude-opus-4-8")?.inputPerMTok == 5, "opus 4.8 rate")
    t.expect(Pricing.rates(for: "claude-opus-4-1")?.inputPerMTok == 15, "opus 4.1 legacy rate")
    t.expect(Pricing.rates(for: "claude-haiku-4-5-20251001")?.outputPerMTok == 5, "haiku 4.5 output rate")
    t.expect(Pricing.rates(for: "claude-3-5-haiku-20241022")?.inputPerMTok == 0.8, "haiku 3.5 legacy rate")
    t.expect(Pricing.rates(for: "some-mystery-model") == nil, "unknown model has no rates")

    t.begin("pricing cost math")
    var usage = ModelUsage(model: "claude-fable-5")
    usage.inputTokens = 1_000_000       // $10
    usage.outputTokens = 1_000_000      // $50
    usage.cacheReadTokens = 1_000_000   // $1 (0.1x)
    usage.cacheWrite5mTokens = 1_000_000 // $12.50 (1.25x)
    usage.cacheWrite1hTokens = 1_000_000 // $20 (2x)
    let cost = Pricing.estimatedCostUSD(for: usage)
    t.expect(cost != nil && abs(cost! - 93.5) < 0.001, "1MTok of everything on fable = $93.50, got \(cost ?? -1)")

    var unknown = ModelUsage(model: "mystery")
    unknown.inputTokens = 500
    t.expect(Pricing.estimatedCostUSD(for: unknown) == nil, "unknown model cost is nil")

    let summary = TodaySummary(byModel: [usage, unknown], generatedAt: Date())
    let total = Pricing.totalEstimatedCostUSD(for: summary)
    t.expect(abs(total.cost - 93.5) < 0.001 && total.hasUnknownModels, "total sums known models and flags unknown")
}
