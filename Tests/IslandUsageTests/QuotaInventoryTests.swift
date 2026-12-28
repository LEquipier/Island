import Foundation
import XCTest

@testable import IslandUsage

final class QuotaInventoryTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_798_425_000)
    private func reading(_ provider: String, account: String = "", origin: String? = nil, age: Double = 0)
        -> UsageReading
    {
        let date = now.addingTimeInterval(-age)
        var item = UsageReading(
            provider: provider, account: account,
            windows: [
                .init(label: "7d", usedPercent: 79, resetsAt: now.addingTimeInterval(600))
            ], updatedAt: date)
        item.origin = origin
        return item
    }
    func testRealisticMixPrefersProvidersOverExtraCodexProfiles() {
        let a = reading("codex", account: "one")
        let b = reading("codex", account: "two", age: 20)
        let claude = reading("claude", origin: "claude-desktop", age: 93_600)
        let cursor = reading("cursor", origin: "orca", age: 132_000)
        let agy = reading("agy", origin: "orca", age: 40)
        let placeholders = (0..<5).map { i in
            UsageReading(
                provider: "codex", account: "inactive-\(i)", balances: [.init(value: 0, unit: "credits")],
                updatedAt: now.addingTimeInterval(-190_000))
        }
        let values = QuotaInventory.resolve(
            stored: [a, b] + placeholders, desktop: [cursor, agy, claude], preferences: .init(), agyFailed: false,
            now: now)
        let shown = QuotaInventory.displayOrder(values, preferred: b.id)
        XCTAssertEqual(shown.count, 5)
        XCTAssertEqual(shown.first?.id, b.id)
        XCTAssertEqual(Set(shown.prefix(4).map(\.provider)), ["codex", "agy", "cursor", "claude"])
        XCTAssertEqual(shown.last?.id, a.id)
        XCTAssertTrue(claude.isHistorical(at: now))
        XCTAssertTrue(cursor.isHistorical(at: now))
        XCTAssertFalse(agy.isHistorical(at: now))
    }
    func testSuppressionAndDesktopDeletionDoNotLeavePhantomCards() {
        let claude = reading("claude", origin: "claude-desktop")
        var p = UsagePreferences()
        let cursor = reading("cursor", origin: "orca")
        p.disabledProviders = ["cursor"]
        XCTAssertEqual(
            QuotaInventory.resolve(stored: [], desktop: [cursor, claude], preferences: p, agyFailed: false, now: now),
            [claude])
        XCTAssertTrue(
            QuotaInventory.resolve(stored: [], desktop: [], preferences: p, agyFailed: false, now: now).isEmpty)
        p.enabled = false
        XCTAssertTrue(
            QuotaInventory.resolve(
                stored: [reading("codex")], desktop: [claude], preferences: p, agyFailed: false, now: now
            ).isEmpty)
    }
    func testExactResetWinsOverMatchingDesktopHistoryAndNeverResurrects() {
        var carried = reading("claude", origin: "migration", age: 7200)
        carried.validUntil = now.addingTimeInterval(600)
        var desktop = reading("claude", origin: "claude-desktop", age: 7200)
        desktop.windows[0].resetsAt = nil
        let inventory: (Date) -> [UsageReading] = { date in
            QuotaInventory.resolve(
                stored: [carried], desktop: [desktop], preferences: .init(), agyFailed: false, now: date)
        }
        XCTAssertEqual(inventory(now), [carried])
        XCTAssertTrue(inventory(now.addingTimeInterval(601)).isEmpty)
        let refreshed = reading("claude", origin: "claude-desktop", age: 1)
        XCTAssertEqual(
            QuotaInventory.resolve(
                stored: [carried], desktop: [refreshed], preferences: .init(), agyFailed: false, now: now), [refreshed])
    }
    func testFreshAccountAndNamedAntigravityConnectionTakePrecedence() {
        let account = reading("agy", origin: "agy-cli", age: 2)
        let orca = reading("agy", origin: "orca", age: 1)
        let p = UsagePreferences()
        XCTAssertEqual(
            QuotaInventory.resolve(stored: [account], desktop: [orca], preferences: p, agyFailed: false, now: now),
            [account])
        XCTAssertEqual(
            QuotaInventory.resolve(stored: [account], desktop: [orca], preferences: p, agyFailed: true, now: now),
            [orca])
        var prefs = p
        let selected = UsageSource(kind: .antigravityCLI, name: "My CLI")
        prefs.sources = [selected]
        let other = reading(selected.id)
        let projected = QuotaInventory.resolve(
            stored: [account, other], desktop: [orca], preferences: prefs, agyFailed: false, now: now)
        XCTAssertEqual(projected.count, 1)
        XCTAssertEqual(projected.first?.name, selected.name)
    }
    func testTheFreshestTimestampDoesNotMaskAnOlderWindow() {
        var cursor = reading("cursor", origin: "orca", age: 40)
        var week = cursor.windows[0]
        week.observedAt = now.addingTimeInterval(-5 * 86400)
        cursor.windows.append(week)
        XCTAssertTrue(cursor.isHistorical(at: now))
        XCTAssertEqual(cursor.earliestObservation, week.observedAt)
    }
    func testTokenActivityIsNeverConvertedToAQuota() {
        let rows = ["codex", "claude", "dsh", "hermes", "opencode"].map { provider in
            UsageBucket(provider: provider, model: "sample", session: "one", date: now, tokens: .init(input: 40))
        }
        let summary = UsageBreakdown(buckets: rows, period: .all, now: now)
        let available = [reading("codex"), reading("claude")]
        XCTAssertEqual(
            summary.activityOnlyProviders(scope: "", readings: available, sources: []), ["dsh", "hermes", "opencode"])
        XCTAssertEqual(summary.activityOnlyProviders(scope: "dsh:", readings: available, sources: []), ["dsh"])
        XCTAssertTrue(summary.activityOnlyProviders(scope: "codex:", readings: available, sources: []).isEmpty)
    }
}

extension QuotaInventoryTests {
    func testRestoringAColdQuotaLedgerNeverReplaysTheOldZero() {
        var book = UsageAlertBook()
        let p = UsagePreferences()
        var prior = UsageReading(
            provider: "codex", account: "old", balances: [.init(value: 0, unit: "credits")],
            updatedAt: now.addingTimeInterval(-200000))
        book.restore(prior, preferences: p, at: now)
        XCTAssertNil(prior.visibleQuota(at: now))
        XCTAssertTrue(book.evaluate(prior, preferences: p, at: now).isEmpty)
        prior.updatedAt = now
        prior.balances = [.init(value: 2, unit: "credits")]
        XCTAssertTrue(book.evaluate(prior, preferences: p, at: now).isEmpty)
        prior.updatedAt = now.addingTimeInterval(2)
        prior.balances = [.init(value: 0, unit: "credits")]
        XCTAssertEqual(book.evaluate(prior, preferences: p, at: prior.updatedAt).map(\.kind), [.lowBalance])
    }

    func testRestoringAnExistingEntryDoesNotConsumeUpcomingCardExpiry() {
        var book = UsageAlertBook()
        let p = UsagePreferences()
        let current = UsageReading(
            provider: "codex", resetCards: .init(count: 2, earliestExpiry: now.addingTimeInterval(8 * 86400)),
            updatedAt: now)
        book.restore(current, preferences: p, at: now)
        let later = now.addingTimeInterval(2 * 86400)
        book.restore(current, preferences: p, at: later)
        XCTAssertEqual(book.evaluate(current, preferences: p, at: later).map(\.kind), [.cardsExpiring])
        XCTAssertTrue(book.evaluate(current, preferences: p, at: later).isEmpty)
    }
}
