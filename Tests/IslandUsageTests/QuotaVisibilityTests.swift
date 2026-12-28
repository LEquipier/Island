import Foundation
import XCTest
@testable import IslandUsage

final class QuotaVisibilityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private let zero = UsageAmount(value: 0, unit: "credits")

    func testMissingWalletIsNotAZeroBalanceOrLowBalanceAlarm() throws {
        let unavailable = #"{"limit_id":"premium","credits":{"has_credits":false,"unlimited":false,"balance":"0"}}"#
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(unavailable.utf8)) as? [String: Any])
        XCTAssertNil(ProviderDecoder.codex(raw, account: "A", now: now))

        var active = raw
        active["primary"] = ["used_percent": 0, "window_minutes": 300, "resets_at": Int(now.timeIntervalSince1970) + 90]
        let current = try XCTUnwrap(ProviderDecoder.codex(active, account: "A", now: now))
        XCTAssertTrue(current.balances.isEmpty)
        XCTAssertEqual(current.visibleQuota(at: now)?.windows.first?.usedPercent, 0)
        XCTAssertNil(current.visibleQuota(at: now.addingTimeInterval(90)))
        var alerts = UsageAlertBook()
        XCTAssertTrue(alerts.evaluate(current, preferences: .init(), at: now).isEmpty)

        let camel: [String: Any] = ["rateLimits": ["credits": ["hasCredits": false, "balance": "0.00"] as [String: Any]]]
        XCTAssertNil(ProviderDecoder.codex(camel, account: "B", now: now))
        var withCards = camel
        withCards["rateLimitResetCredits"] = ["availableCount": 1]
        XCTAssertEqual(ProviderDecoder.codex(withCards, account: "B", now: now)?.visibleQuota(at: now)?.resetCards?.count, 1)
    }

    func testRealZeroUnlimitedAndPositiveBalancesRemainDistinct() throws {
        for credits in [["has_credits": true, "balance": "0"] as [String: Any],
                        ["hasCredits": true, "balance": 0], ["balance": "0.00"]] {
            let reading = try XCTUnwrap(ProviderDecoder.codex(["credits": credits], account: "A", now: now))
            XCTAssertEqual(reading.visibleQuota(at: now)?.balances, [zero])
            var alerts = UsageAlertBook()
            XCTAssertEqual(alerts.evaluate(reading, preferences: .init(), at: now).map(\.kind), [.lowBalance])
        }
        XCTAssertNil(ProviderDecoder.codex(["credits": ["unlimited": true, "balance": "0"] as [String: Any]],
                                           account: "A", now: now))
        let positive = try XCTUnwrap(ProviderDecoder.codex(["credits": ["hasCredits": false, "balance": "12.5"] as [String: Any]],
                                                         account: "A", now: now))
        XCTAssertEqual(positive.visibleQuota(at: now.addingTimeInterval(86400 * 10))?.balance?.value, 12.5)
    }

    func testLegacyZeroFallbackIsNarrowAndDoesNotMutateHistory() {
        let old = now.addingTimeInterval(-86400)
        let expired = UsageWindow(label: "5h", usedPercent: 100, resetsAt: now)
        let active = UsageWindow(label: "7d", usedPercent: 100, resetsAt: now.addingTimeInterval(7200))
        var row = UsageReading(provider: "codex", account: "A", windows: [expired, active], balances: [zero], updatedAt: old)
        XCTAssertEqual(row.visibleQuota(at: now)?.windows, [active])
        XCTAssertEqual(row.windows, [expired, active])
        XCTAssertNil(row.visibleQuota(at: now.addingTimeInterval(7200)))
        XCTAssertEqual(row.balances, [zero])
        row.windows = []
        XCTAssertNotNil(row.visibleQuota(at: now.addingTimeInterval(-1)))
        XCTAssertNil(row.visibleQuota(at: now))
        row.validUntil = now.addingTimeInterval(60)
        XCTAssertNotNil(row.visibleQuota(at: now))
        XCTAssertNil(row.visibleQuota(at: now.addingTimeInterval(60)))
        row.validUntil = nil
        row.resetCards = .init(count: 1, earliestExpiry: now.addingTimeInterval(10))
        XCTAssertNotNil(row.visibleQuota(at: now))
        XCTAssertNil(row.visibleQuota(at: now.addingTimeInterval(10)))
        row.resetCards = nil
        row.provider = "custom.fixture"
        XCTAssertNotNil(row.visibleQuota(at: now))
        row.provider = "codex"
        row.balances = [.init(value: 0, limit: 100, unit: "credits")]
        XCTAssertNotNil(row.visibleQuota(at: now))
    }

    @MainActor func testSevenLegacyCardsProjectToTwoActiveAccountsWithoutMergingEqualWindows() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "IslandQuotaVisibilityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        let center = UsageCenter(root: home, home: home, defaults: defaults)
        center.isPreview = true
        let current = Date()
        let week = UsageWindow(label: "7d", usedPercent: 73, resetsAt: current.addingTimeInterval(7200))
        let past = UsageWindow(label: "5h", usedPercent: 91, resetsAt: current.addingTimeInterval(-7200))
        let fixtures: [(String, Double, [UsageWindow])] = [
            ("Current", 0.1, [week]), ("Second · premium", 36, [week]),
            ("Old A", 300, [past, past]), ("Old B", 500, [past]),
            ("Old C", 290, []), ("Old D", 350, []), ("Old E · premium", 37, [])
        ]
        for (account, hours, windows) in fixtures {
            let reading = UsageReading(provider: "codex", account: account, windows: windows, balances: [zero],
                                       updatedAt: current.addingTimeInterval(-hours * 3600))
            let copy = try JSONDecoder().decode(UsageReading.self, from: JSONEncoder().encode(reading))
            center.accept(.init(source: "codex", reading: copy, timestamp: copy.updatedAt))
        }
        XCTAssertEqual(center.readings.map(\.account), ["Current", "Second · premium"])
        center.setActiveAgent("codex", account: "Second · premium")
        XCTAssertEqual(center.preferredReading?.account, "Second · premium")
        let other = UsageReading(provider: "claude", account: "Other", windows: [week])
        center.accept(.init(source: "claude", reading: other))
        XCTAssertEqual(Set(center.readings.map(\.provider)), ["claude", "codex"])
    }

    func testTranscriptWithoutWalletKeepsValidLimitAndTokenStatistics() throws {
        var cursor = LogCursor(provider: "codex", account: "A", session: "test")
        let active: [String: Any] = ["secondary": ["usedPercent": 48, "windowDurationMins": 10080,
                                                      "resetsAt": Int(now.timeIntervalSince1970) + 3600]]
        let disabled: [String: Any] = ["credits": ["has_credits": false, "balance": "0"] as [String: Any]]
        for (index, quota) in [active, disabled].enumerated() {
            let payload: [String: Any] = ["type": "token_count", index == 0 ? "rateLimits" : "rate_limits": quota,
                                          "info": ["last_token_usage": ["input_tokens": 9]]]
            cursor.parseCodex(["type": "event_msg", "payload": payload], at: now.addingTimeInterval(Double(index)))
        }
        XCTAssertEqual(cursor.readings.count, 1)
        XCTAssertEqual(cursor.readings.values.first?.visibleQuota(at: now)?.windows.first?.usedPercent, 48)
        XCTAssertEqual(cursor.rows.values.reduce(0) { $0 + $1.tokens.total }, 18)
    }
}
