import Combine
import Foundation
import XCTest
@testable import IslandUsage

final class UsageRefreshTests: XCTestCase {
    func testResumesArchiveBatchesAndUpdatesOnlyChangedFiles() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let folder = home.appendingPathComponent(".codex/sessions/2026/12/20")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date()
        let token = Data("{\"type\":\"token_usage_record\",\"payload\":{\"usage\":{\"input_tokens\":10}}}\n".utf8)
        func append(_ data: Data, to path: URL) throws {
            let writer = try FileHandle(forWritingTo: path)
            defer { try? writer.close() }
            try writer.seekToEnd()
            try writer.write(contentsOf: data)
        }
        let hot = folder.appendingPathComponent("rollout-0.jsonl")
        let cold = folder.appendingPathComponent("rollout-1.jsonl")
        for number in 0..<12 {
            try token.write(to: folder.appendingPathComponent("rollout-\(number).jsonl"))
        }
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-172800)], ofItemAtPath: cold.path)
        let store = UsageIndex(home: home, root: home.appendingPathComponent(".island"))
        for remaining in (0..<12).reversed() {
            let scan = await store.scan(budget: 0, now: now)
            XCTAssertEqual(scan?.pending, remaining)
            if remaining == 0 {
                XCTAssertEqual(scan?.buckets.reduce(0) { $0 + $1.tokens.total }, 120)
            } else if remaining < 11 {
                XCTAssertEqual(scan?.hasSnapshot, false)
            }
        }
        try append(Data("{\"type\":\"unrelated\"}\n".utf8), to: hot)
        let noise = await store.scan(now: now.addingTimeInterval(8))
        XCTAssertNil(noise)
        try append(token, to: hot)
        try append(token, to: cold)
        let changed = await store.scan(now: now.addingTimeInterval(16))
        XCTAssertEqual(changed?.buckets.reduce(0) { $0 + $1.tokens.total }, 130)
        let old = await store.scan(now: now.addingTimeInterval(32))
        XCTAssertEqual(old?.buckets.reduce(0) { $0 + $1.tokens.total }, 140)
        let added = folder.appendingPathComponent("rollout-added.jsonl")
        try token.write(to: added)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: folder.path)
        let fresh = await store.scan(now: now.addingTimeInterval(64))
        XCTAssertEqual(fresh?.buckets.reduce(0) { $0 + $1.tokens.total }, 150)
        try fm.removeItem(at: hot)
        let deleted = await store.scan(now: now.addingTimeInterval(96))
        XCTAssertEqual(deleted?.buckets.reduce(0) { $0 + $1.tokens.total }, 130)
        let steady = await store.scan(now: now.addingTimeInterval(128))
        XCTAssertNil(steady)
        let quota = #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":23,"window_minutes":300}}}}"#
        try append(Data((quota + "\n").utf8), to: added)
        let quotaOnly = await store.scan(now: now.addingTimeInterval(136))
        XCTAssertEqual(quotaOnly?.readings.first?.summary(), "23%")
        XCTAssertEqual(quotaOnly?.hasSnapshot, false)
        XCTAssertEqual(quotaOnly?.buckets.count, 0)
    }

    func testHeatmapExcludesPaddingFromScaleAndHover() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        calendar.firstWeekday = 2
        let today = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: 1, day: 2)))
        let yesterday = today.addingTimeInterval(-86400)
        let padding = yesterday.addingTimeInterval(-86400)
        let data = [UsageBucket(provider: "codex", model: "a", session: "a", date: yesterday, tokens: .init(input: 1)),
                    UsageBucket(provider: "codex", model: "a", session: "b", date: padding, tokens: .init(input: 1000))]
        let breakdown = UsageBreakdown(buckets: data, period: .all, now: today, calendar: calendar)
        let grid = UsageHeatmapGrid(activity: breakdown.activity, year: 2026, today: today, calendar: calendar)
        XCTAssertEqual(grid.first, 3)
        XCTAssertEqual(grid.activeDays, 1)
        XCTAssertEqual(grid.levels, [0, 0, 0, 4, 0])
        let size = CGSize(width: 10, height: 70)
        XCTAssertEqual(grid.index(at: .init(x: 1, y: 35), size: size), 3)
        for point in [CGPoint(x: 1, y: 15), CGPoint(x: 1, y: 55), CGPoint(x: -1, y: 35), CGPoint(x: 1, y: 70)] {
            XCTAssertNil(grid.index(at: point, size: size))
        }
    }

    func testDayBoundaryAndAccountMenuAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for (month, day, hours) in [(3, 8, 23), (11, 1, 25)] {
            let date = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: month, day: day)))
            let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: date))
            let data = [
                UsageBucket(provider: "codex", account: "A", model: "a", session: "a", date: date, tokens: .init(input: 1)),
                UsageBucket(provider: "codex", account: "A", model: "a", session: "b", date: tomorrow, tokens: .init(input: 10)),
                UsageBucket(provider: "codex", account: "B", model: "b", session: "c", date: date, tokens: .init(input: 100))
            ]
            let daily = UsageBreakdown(buckets: data, period: .today, accountID: "codex:A", now: date, calendar: calendar)
            XCTAssertEqual(daily.total.tokens.total, 1)
            XCTAssertEqual(daily.trend.count, hours)
            XCTAssertEqual(daily.accounts.count, 2)
        }
    }

    @MainActor func testDuplicateReadingsAndRepeatedErrorsDoNotRepublish() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "IslandRefreshTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let center = UsageCenter(root: root, home: root, defaults: defaults)
        let reading = UsageReading(provider: "codex", windows: [.init(label: "5h", usedPercent: 15)])
        let envelope = UsageEnvelope(source: "codex", reading: reading)
        XCTAssertTrue(center.accept(envelope))
        var updates = 0
        let token = center.objectWillChange.sink { updates += 1 }
        defer { token.cancel() }
        XCTAssertFalse(center.accept(envelope))
        XCTAssertEqual(updates, 0)
        center.accept(.init(source: "codex", failure: .network))
        center.accept(.init(source: "codex", failure: .network))
        XCTAssertEqual(updates, 1)
        center.accept(envelope)
        XCTAssertNil(center.lastError["codex"])
        XCTAssertEqual(updates, 2)
    }
}
