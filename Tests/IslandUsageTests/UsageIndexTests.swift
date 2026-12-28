import Foundation
import XCTest
@testable import IslandUsage

final class UsageIndexTests: XCTestCase {
    let id = "6D022BA6-E012-4291-AF52-FC04D527499D"
    let iso = "2026-12-26T09:33:26.000Z"

    func testIncrementalCodexAndOrcaSymlinkDeduplication() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let root = home.appendingPathComponent(".island")
        let sessions = home.appendingPathComponent(".codex/sessions")
        let alias = home.appendingPathComponent("Library/Application Support/orca/codex-accounts/a/home")
        try fm.createDirectory(at: sessions, withIntermediateDirectories: true)
        try fm.createDirectory(at: alias, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias.appendingPathComponent("sessions"), withDestinationURL: sessions)
        let file = sessions.appendingPathComponent("rollout-2026-12-26-\(id).jsonl")
        let start = """
        {"type":"session_meta","timestamp":"\(iso)","payload":{"id":"\(id)","creator_account_id":"unlogged-private-id"}}
        {"type":"turn_context","timestamp":"\(iso)","payload":{"model":"gpt-6.3-astra"}}
        {"type":"event_msg","timestamp":"\(iso)","payload":{"type":"task_started"}}
        {"type":"response_item","timestamp":"\(iso)","payload":{"type":"message","role":"user","content":"not persisted"}}
        {"type":"token_usage_record","timestamp":"\(iso)","payload":{"thread_id":"another-thread","usage":{"input_tokens":999}}}
        {"type":"token_usage_record","timestamp":"\(iso)","payload":{"thread_id":"\(id)","response_id":"r1","usage":{"input_tokens":100,"cached_input_tokens":70,"cache_write_input_tokens":10,"output_tokens":60,"reasoning_output_tokens":30}}}
        {"type":"event_msg","timestamp":"\(iso)","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100,"output_tokens":60}},"rate_limits":{"limit_id":"codex","primary":{"used_percent":22,"window_minutes":300},"secondary":{"used_percent":54,"window_minutes":10080}}}}
        """
        try Data((start + "\n{\"type\":\"token_usage").utf8).write(to: file)
        let store = UsageIndex(home: home, root: root)
        let firstScan = await store.scan(full: true, budget: 20)
        let first = try XCTUnwrap(firstScan)
        XCTAssertEqual(first.pending, 0)
        XCTAssertEqual(first.buckets.count, 1)
        XCTAssertEqual(first.buckets.first?.tokens, .init(input: 20, output: 30, cacheRead: 70, cacheWrite: 10, reasoning: 30))
        XCTAssertEqual(first.buckets.first?.messages, 1)
        XCTAssertEqual(first.readings.count, 1)
        XCTAssertEqual(first.readings.first?.summary(), "22% · 54%")
        XCTAssertNotEqual(first.readings.first?.account, "unlogged-private-id")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("_record\",\"timestamp\":\"\(iso)\",\"payload\":{\"thread_id\":\"\(id)\",\"response_id\":\"r2\",\"usage\":{\"input_tokens\":50}}}\n".utf8))
        try handle.close()
        let rescan = await store.scan(full: true, budget: 20)
        XCTAssertEqual(rescan?.buckets.first?.tokens.total, 210)
        let reloaded = UsageIndex(home: home, root: root)
        let loaded = await reloaded.scan(full: true, budget: 20)
        XCTAssertEqual(loaded?.buckets.first?.tokens.total, 210)
        let cache = try Data(contentsOf: root.appendingPathComponent("usage/index-v2.plist"))
        XCTAssertNil(cache.range(of: Data("unlogged-private-id".utf8)))
        XCTAssertNil(cache.range(of: Data("not persisted".utf8)))
        try Data((start + "\n").utf8).write(to: file, options: .atomic)
        let replaced = await reloaded.scan(full: true, budget: 20)
        XCTAssertEqual(replaced?.buckets.first?.tokens.total, 160)
        let disabled = await reloaded.scan(disabled: ["codex"], full: true)
        XCTAssertEqual(disabled?.buckets, [])
    }

    func testOlderCodexCumulativeAvoidsRepeatCounts() {
        var cursor = LogCursor(provider: "codex", session: "test")
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        for input in [10, 10, 20, 30, 30] {
            cursor.parseCodex(["type":"event_msg", "payload":["type":"token_count", "info":["total_token_usage":["input_tokens":input], "last_token_usage":["input_tokens":10]]]], at: date)
        }
        XCTAssertEqual(cursor.rows.values.first?.tokens.total, 30)
    }

    func testClaudeStreamingUsageAndSkillDeduplication() {
        var cursor = LogCursor(provider: "claude", session: "test")
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        for output in [2, 13, 20] {
            let msg: [String: Any] = [
                "id":"m1", "model":"claude-sonnet-4-6",
                "content":[["type":"tool_use", "name":"Skill", "input":["skill":"apple-review"]]],
                "usage":["input_tokens":10, "cache_read_input_tokens":24, "cache_creation_input_tokens":13,
                         "cache_creation":["ephemeral_1h_input_tokens":3], "output_tokens":output] as [String: Any]]
            cursor.parseClaude(["type":"assistant", "message":msg], at: date)
        }
        let bucket = cursor.rows.values.first
        XCTAssertEqual(bucket?.tokens, .init(input: 10, output: 20, cacheRead: 24, cacheWrite: 10, cacheLongWrite: 3))
        XCTAssertEqual(bucket?.skills, ["apple-review":1])
        XCTAssertEqual(bucket?.estimatedCost ?? 0, (30 + 300 + 7.2 + 37.5 + 18) / 1_000_000, accuracy: 1e-12)
    }

    func testPeriodsAndAccountFilters() throws {
        let now = try XCTUnwrap(Dates.iso8601(iso))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let rows = [
            UsageBucket(provider: "codex", account: "A", model: "gpt-6.2-sol", session: "s1", date: now, tokens: .init(input: 100)),
            UsageBucket(provider: "codex", account: "B", model: "gpt-6.2-sol", session: "s2", date: now.addingTimeInterval(-86400), tokens: .init(input: 70)),
            UsageBucket(provider: "codex", account: "A", model: "unknown", session: "s3", date: now.addingTimeInterval(-86400 * 8), tokens: .init(input: 40))]
        let today = UsageBreakdown(buckets: rows, period: .today, now: now, calendar: calendar)
        XCTAssertEqual(today.trend.count, 24)
        XCTAssertEqual(today.total.sessionCount, 1)
        XCTAssertEqual(today.total.tokens.total, 100)
        XCTAssertEqual(today.activity.count, 3)
        let week = UsageBreakdown(buckets: rows, period: .week, now: now, calendar: calendar)
        XCTAssertEqual(week.trend.count, 7)
        XCTAssertEqual(week.total.tokens.total, 170)
        let month = UsageBreakdown(buckets: rows, period: .month, accountID: "codex:A", now: now, calendar: calendar)
        XCTAssertEqual(month.trend.count, 30)
        XCTAssertEqual(month.total.tokens.total, 140)
        XCTAssertTrue(month.total.hasPartialCost)
    }

    func testChunkBoundariesAndSkippedOutputData() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".codex/sessions/rollout-2026-12-26-\(id).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bytes = Data()
        for (n, offset) in [1, 4, 37, 300, 641, 1024].enumerated() {
            let filler = 262144 - bytes.count % 262144 - offset - 1
            bytes.append(Data(repeating: 32, count: max(0, filler)))
            bytes.append(10)
            let record = """
            {"type":"token_usage_record","timestamp":"\(iso)","payload":{"thread_id":"\(id)","response_id":"response-\(n)","usage":{"input_tokens":10,"output_tokens":4},"padding":"\(String(repeating: "x", count: 2000))"}}
            """
            bytes.append(Data((record + "\n").utf8))
        }
        bytes.append(Data(#"{"type":"event_msg","payload":{"type":"item_completed","content_token_count":50,"padding":""#.utf8))
        bytes.append(Data(repeating: 120, count: 5 * 1024 * 1024))
        bytes.append(Data("\"}}\n".utf8))
        bytes.append(Data(#"{"type":"token_usage_record","payload":{"response_id":"r-final","usage":{"input_tokens":6}}}"#.utf8))
        try bytes.write(to: file)
        let index = UsageIndex(home: home, root: home.appendingPathComponent(".island"))
        let result = await index.scan(full: true)
        XCTAssertEqual(result?.buckets.reduce(0) { $0 + $1.tokens.total }, 90)
        XCTAssertEqual(result?.unreadable, 0)
        let unchanged = await index.scan()
        XCTAssertNil(unchanged)
    }
}
