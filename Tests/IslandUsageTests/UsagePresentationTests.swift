import Foundation
import IslandCore
import XCTest
@testable import IslandUsage

final class UsagePresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    @MainActor private func fixture() throws -> UsageCenter {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "IslandUsagePresentationTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let center = UsageCenter(root: root, home: root, defaults: defaults)
        center.isPreview = true
        return center
    }

    @MainActor func testAccountDisplayIsStableAndPreservesOriginalIdentity() throws {
        let center = try fixture()
        let one = UsageReading(provider: "codex", account: "first@example.invalid")
        let two = UsageReading(provider: "codex", account: "second@example.invalid")
        XCTAssertEqual(center.accountTitle(one), one.account)
        center.preferences.hideAccountEmails = true
        let first = center.accountTitle(one)
        XCTAssertFalse(first.contains("first"))
        XCTAssertNotEqual(first, center.accountTitle(two))
        XCTAssertEqual(first, center.accountTitle(provider: "codex", account: one.account))
        center.preferences.accountNames[one.id] = "team@example.invalid"
        XCTAssertEqual(first, center.accountTitle(one))
        center.preferences.accountNames[two.id] = "Studio"
        XCTAssertEqual(center.accountTitle(two), "Studio")
        center.preferences.hideAccountEmails = false
        XCTAssertEqual(center.accountTitle(one), "team@example.invalid")
        XCTAssertEqual(one.id, "codex:first@example.invalid")
    }

    @MainActor func testPreferencesMigrationAndCreditUnitsAreDisplayOnly() throws {
        let center = try fixture()
        let defaults = center.defaults
        defaults.set(Data(#"{"remaining":false}"#.utf8), forKey: UsagePreferences.storageKey)
        let restored = UsagePreferences.load(from: defaults)
        XCTAssertFalse(restored.remaining)
        XCTAssertFalse(restored.hideAccountEmails)
        XCTAssertEqual(restored.codexCreditDisplay, .credits)
        let wallet = UsageAmount(value: 125, limit: 250, unit: "credits")
        let reading = UsageReading(provider: "codex", balances: [wallet])
        XCTAssertEqual(center.summary(for: reading), "125 credits")
        center.preferences.codexCreditDisplay = .estimatedUSD
        center.preferences.hideAccountEmails = true
        let p = center.preferences
        p.persist(in: defaults)
        XCTAssertEqual(UsagePreferences.load(from: defaults), p)
        XCTAssertEqual(center.summary(for: reading), "≈$5.00")
        XCTAssertEqual(p.displayBalance(wallet, provider: "codex", value: wallet.limit), "≈$10.00")
        XCTAssertEqual(p.displayBalance(wallet, provider: "codex", value: 0.1), "<$0.01")
        XCTAssertEqual(p.displayBalance(wallet, provider: "claude"), "125 credits")
        XCTAssertEqual(reading.balances, [wallet])
        var mixed = reading
        mixed.windows = [.init(label: "5h", usedPercent: 40)]
        XCTAssertEqual(center.summary(for: mixed), "60%")
    }

    @MainActor func testMenuBarFollowsSourceDisplayMode() throws {
        let center = try fixture()
        let source = UsageSource(name: "Fixture")
        center.preferences.sources = [source]
        let reading = UsageReading(provider: source.id, windows: [.init(label: "7d", usedPercent: 33)],
                                   balances: [.init(value: 15, limit: 42, unit: "points")])
        center.preferences.sources[0].display = .total
        XCTAssertEqual(center.summary(for: reading), "15 points / 42 points")
        center.preferences.sources[0].display = .value
        XCTAssertEqual(center.summary(for: reading), "15 points")
        center.preferences.sources[0].display = .windows
        XCTAssertEqual(center.summary(for: reading), "67%")
    }

    func testUnlinkedHistoryIsNotCountedAgainstKnownAccounts() {
        let rows = [
            UsageBucket(provider: "codex", model: "m", session: "a", date: now, tokens: .init(input: 10)),
            UsageBucket(provider: "codex", account: "work:user", model: "m", session: "b", date: now, tokens: .init(input: 2))
        ]
        let activity = UsageBreakdown(buckets: rows, period: .all, accountID: "codex:work:user", now: now)
        XCTAssertEqual(activity.total.tokens.total, 2)
        XCTAssertEqual(activity.unlinkedHistory(for: "codex:work:user"), "codex:")
        XCTAssertNil(activity.unlinkedHistory(for: "codex:"))
        XCTAssertNil(activity.unlinkedHistory(for: "claude:team"))
        XCTAssertEqual(UsageBreakdown(buckets: rows, period: .all, accountID: "codex:", now: now).total.tokens.total, 10)
    }

    @MainActor func testLastKnownDataSurvivesFailuresAndOutOfOrderEvents() throws {
        let center = try fixture()
        let source = UsageSource(name: "Offline")
        center.preferences.sources = [source]
        var current = UsageReading(provider: source.id, balances: [.init(value: 9, unit: "units")], updatedAt: now)
        center.accept(.init(source: source.id, reading: current, timestamp: now))
        center.accept(.init(source: source.id, failure: .auth, timestamp: now.addingTimeInterval(-1)))
        XCTAssertNil(center.lastKnownHint(for: current))
        center.accept(.init(source: source.id, failure: .network, timestamp: now.addingTimeInterval(1)))
        var stale = current
        stale.updatedAt = now.addingTimeInterval(-3)
        center.accept(.init(source: source.id, reading: stale, timestamp: stale.updatedAt))
        XCTAssertNotNil(center.lastKnownHint(for: current))
        XCTAssertEqual(center.readings.first?.updatedAt, now)
        current.updatedAt = now.addingTimeInterval(10)
        center.accept(.init(source: source.id, reading: current, timestamp: current.updatedAt))
        XCTAssertNil(center.lastKnownHint(for: current))

        let cli = UsageReading(provider: "codex", account: "CLI", updatedAt: now)
        center.codexSnapshot = .init(reading: cli, fingerprint: "offline", firstCreditID: nil, lastRedemption: nil)
        center.codexRefreshError = "offline"
        XCTAssertNotNil(center.lastKnownHint(for: cli))
        XCTAssertNil(center.lastKnownHint(for: UsageReading(provider: "codex", account: "other", updatedAt: now)))
    }

    func testGoalWarningsDoNotOverrideQuestionsOrLeakAddresses() throws {
        var gate = SessionNotificationGate()
        var event = IslandEvent(agent: "codex", sessionID: "s", phase: .completed, timestamp: now,
                                title: "private@example.invalid", message: "contact work@example.invalid",
                                metadata: ["project": "team@example.invalid"])
        for warning in [GoalWarning.blocked, .budget, .usage] {
            event.metadata["goalStatus"] = warning.rawValue
            let notice = try XCTUnwrap(BarkMessage(event: event, detailed: true, hideEmails: true))
            XCTAssertEqual(notice.category, "warning")
            XCTAssertTrue(notice.title.contains(warning.title))
            XCTAssertFalse((notice.title + notice.body).contains("@"))
            XCTAssertEqual(gate.next(event, now: now), warning.sound)
            XCTAssertNil(gate.next(event, now: now))
        }
        event.phase = .approval
        XCTAssertEqual(BarkMessage(event: event, detailed: false)?.category, "approval")
        event.phase = .question
        XCTAssertEqual(BarkMessage(event: event, detailed: false)?.category, "question")
        event.phase = .completed
        event.metadata["goalStatus"] = "complete"
        XCTAssertEqual(BarkMessage(event: event, detailed: false)?.category, "completed")
        XCTAssertEqual(gate.next(event, now: now), .taskComplete)
    }

    func testSimultaneousAlertsStaySeparateAndSurviveWindowReordering() throws {
        var book = UsageAlertBook()
        var p = UsagePreferences()
        let short = UsageWindow(label: "5h", usedPercent: 81)
        var long = UsageWindow(label: "7d", usedPercent: 86)
        var reading = UsageReading(provider: "codex", windows: [short, long], updatedAt: now)
        let first = book.evaluate(reading, preferences: p, at: now)
        XCTAssertEqual(first.map(\.windowLabel), ["5h", "7d"])
        XCTAssertEqual(Set(first.map(\.notificationKey)).count, 2)
        reading.updatedAt.addTimeInterval(1)
        reading.windows = [long]
        XCTAssertTrue(book.evaluate(reading, preferences: p, at: reading.updatedAt).isEmpty)
        long.usedPercent = 100
        reading.updatedAt.addTimeInterval(1)
        reading.windows = [long]
        let exhausted = try XCTUnwrap(book.evaluate(reading, preferences: p, at: reading.updatedAt).first)
        XCTAssertEqual(exhausted.kind, .exhausted)
        XCTAssertEqual(exhausted.notificationKey, first.last?.notificationKey)
        p.warnLong = false
        reading.updatedAt.addTimeInterval(1)
        reading.windows = [.init(label: "7d", usedPercent: 0)]
        let recovered = try XCTUnwrap(book.evaluate(reading, preferences: p, at: reading.updatedAt).first)
        XCTAssertEqual(recovered.kind, .restored)
        XCTAssertEqual(recovered.notificationKey, exhausted.notificationKey)
    }

    func testCardCountsAndExpirationsUseOnlyKnownDates() throws {
        let later = now.addingTimeInterval(3600)
        let first = now.addingTimeInterval(600)
        let cards = try XCTUnwrap(ProviderDecoder.cards(["reset_cards": [
            ["expires_at": first.timeIntervalSince1970], ["expires_at": later.timeIntervalSince1970],
            ["expires_at": now.timeIntervalSince1970, "status": "used"] as [String: Any]
        ]]))
        XCTAssertEqual(cards.count, 2)
        let decoded = try JSONDecoder().decode(UsageResetCards.self, from: JSONEncoder().encode(cards))
        XCTAssertEqual(decoded.available(at: first)?.count, 1)
        XCTAssertEqual(decoded.available(at: first)?.earliestExpiry, later)
        XCTAssertEqual(decoded.available(at: later)?.count, 0)
        XCTAssertNil(UsageResetCards(count: 3, earliestExpiry: first).available(at: first))
        var book = UsageAlertBook()
        let reading = UsageReading(provider: "codex", resetCards: cards, updatedAt: now)
        let initial = book.evaluate(reading, preferences: .init(), at: now)
        XCTAssertEqual(initial.map(\.kind), [.cardsAdded, .cardsExpiring])
        XCTAssertEqual(initial.map(\.cardCount), [2, 2])
        XCTAssertEqual(book.evaluate(reading, preferences: .init(), at: first).first?.cardCount, 1)
        XCTAssertTrue(book.evaluate(reading, preferences: .init(), at: later).isEmpty)
    }
}
