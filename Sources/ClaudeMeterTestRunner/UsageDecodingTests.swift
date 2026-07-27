import Foundation
import ClaudeMeterCore

func usageDecodingTests(_ t: inout TestRun) throws {
    t.begin("decodes captured probe response")
    guard let url = Bundle.module.url(
        forResource: "usage-response", withExtension: "json", subdirectory: "Fixtures") else {
        t.fail("fixture usage-response.json missing")
        return
    }
    let snapshot = try UsageDecoding.snapshot(fromJSON: Data(contentsOf: url))
    t.expect(snapshot.limits.count == 3, "expected 3 limits, got \(snapshot.limits.count)")
    if let session = snapshot.limit(id: "session") {
        t.expect(session.percent == 29, "session percent 29, got \(session.percent)")
        t.expect(session.displayName == "Session (5h)", "session display name, got \(session.displayName)")
        t.expect(session.resetsAt != nil, "session resets_at parsed")
    } else {
        t.fail("session limit missing")
    }
    if let scoped = snapshot.limits.first(where: { $0.kind == "weekly_scoped" }) {
        t.expect(scoped.scopeModel == "Fable", "scope model Fable, got \(scoped.scopeModel ?? "nil")")
        t.expect(scoped.displayName == "Weekly (Fable)", "scoped display name, got \(scoped.displayName)")
        t.expect(scoped.id == "weekly_scoped:Fable", "scoped id, got \(scoped.id)")
    } else {
        t.fail("weekly_scoped limit missing")
    }
    t.expect(snapshot.worst?.id == "session", "worst limit is session")

    t.begin("falls back to legacy blocks")
    let legacyJSON = """
    {"five_hour": {"utilization": 55.5, "resets_at": "2026-07-19T11:40:00Z"},
     "seven_day": {"utilization": 12}}
    """
    let legacy = try UsageDecoding.snapshot(fromJSON: Data(legacyJSON.utf8))
    t.expect(legacy.limits.map(\.id) == ["session", "weekly_all"], "legacy ids, got \(legacy.limits.map(\.id))")
    t.expect(legacy.limit(id: "session")?.percent == 55.5, "legacy session percent")
    t.expect(legacy.limit(id: "weekly_all")?.resetsAt == nil, "legacy missing resets_at is nil")

    t.begin("tolerates empty and unknown fields")
    let empty = try UsageDecoding.snapshot(fromJSON: Data("{}".utf8))
    t.expect(empty.limits.isEmpty, "empty response yields no limits")
    t.expect(empty.worst == nil, "empty response has no worst")
    let unknownJSON = """
    {"limits": [{"kind": "lunar_cycle", "percent": 40},
                {"kind": null, "percent": 10},
                {"kind": "session"}]}
    """
    let unknown = try UsageDecoding.snapshot(fromJSON: Data(unknownJSON.utf8))
    t.expect(unknown.limits.map(\.kind) == ["lunar_cycle"], "keeps only complete entries, got \(unknown.limits.map(\.kind))")
    t.expect(unknown.limits.first?.displayName == "Lunar Cycle", "unknown kind prettified")

    t.begin("parses ISO8601 date variants")
    let micro = UsageDecoding.parseISO8601("2026-07-19T11:40:00.291692+00:00")
    t.expect(micro != nil, "microsecond fraction parses")
    let milli = UsageDecoding.parseISO8601("2026-07-19T11:40:00.291Z")
    t.expect(milli != nil, "millisecond fraction parses")
    let plain = UsageDecoding.parseISO8601("2026-07-19T11:40:00Z")
    t.expect(plain != nil, "no fraction parses")
    if let micro, let plain {
        t.expect(abs(micro.timeIntervalSince(plain)) < 1, "fraction precision agrees within 1s")
    }
    t.expect(UsageDecoding.parseISO8601(nil) == nil, "nil in, nil out")
    t.expect(UsageDecoding.parseISO8601("not a date") == nil, "garbage in, nil out")
}
