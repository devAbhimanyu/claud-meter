import Foundation

/// Static API-equivalent price table for the "estimated cost" line.
/// Subscription usage isn't billed per token — this mirrors what the same
/// tokens would cost via the API (the ccusage convention). Rates are USD per
/// million tokens; cache rates derive from input price (read 0.1×,
/// 5-minute write 1.25×, 1-hour write 2×).
public enum Pricing {
    public struct Rates: Sendable {
        public let inputPerMTok: Double
        public let outputPerMTok: Double
        public var cacheReadPerMTok: Double { inputPerMTok * 0.1 }
        public var cacheWrite5mPerMTok: Double { inputPerMTok * 1.25 }
        public var cacheWrite1hPerMTok: Double { inputPerMTok * 2.0 }
    }

    /// Checked in order — first substring match wins, so specific patterns
    /// (legacy Opus 4.1 pricing, Haiku 3.x) come before the family catch-alls.
    private static let table: [(pattern: String, rates: Rates)] = [
        ("fable", Rates(inputPerMTok: 10, outputPerMTok: 50)),
        ("mythos", Rates(inputPerMTok: 10, outputPerMTok: 50)),
        ("opus-4-1", Rates(inputPerMTok: 15, outputPerMTok: 75)),
        ("opus-4-2025", Rates(inputPerMTok: 15, outputPerMTok: 75)),
        ("3-opus", Rates(inputPerMTok: 15, outputPerMTok: 75)),
        // Opus 4.5 through 4.8.
        ("opus", Rates(inputPerMTok: 5, outputPerMTok: 25)),
        // Sonnet 5 sticker price (intro $2/$10 runs through 2026-08-31).
        ("sonnet", Rates(inputPerMTok: 3, outputPerMTok: 15)),
        ("3-5-haiku", Rates(inputPerMTok: 0.8, outputPerMTok: 4)),
        ("3-haiku", Rates(inputPerMTok: 0.25, outputPerMTok: 1.25)),
        ("haiku", Rates(inputPerMTok: 1, outputPerMTok: 5)),
    ]

    public static func rates(for model: String) -> Rates? {
        table.first { model.contains($0.pattern) }?.rates
    }

    /// Nil when the model isn't in the table (shown as "—" in the UI).
    public static func estimatedCostUSD(for usage: ModelUsage) -> Double? {
        guard let rates = rates(for: usage.model) else { return nil }
        let mtok = 1_000_000.0
        return Double(usage.inputTokens) / mtok * rates.inputPerMTok
            + Double(usage.outputTokens) / mtok * rates.outputPerMTok
            + Double(usage.cacheReadTokens) / mtok * rates.cacheReadPerMTok
            + Double(usage.cacheWrite5mTokens) / mtok * rates.cacheWrite5mPerMTok
            + Double(usage.cacheWrite1hTokens) / mtok * rates.cacheWrite1hPerMTok
    }

    /// Sum over the models with known rates; flags whether anything was skipped.
    public static func totalEstimatedCostUSD(for summary: TodaySummary) -> (cost: Double, hasUnknownModels: Bool) {
        var cost = 0.0
        var hasUnknown = false
        for usage in summary.byModel {
            if let modelCost = estimatedCostUSD(for: usage) {
                cost += modelCost
            } else {
                hasUnknown = true
            }
        }
        return (cost, hasUnknown)
    }
}
