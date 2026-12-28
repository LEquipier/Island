import Foundation
import IslandCore
import XCTest
@testable import IslandUsage

final class CrossFeatureTests: XCTestCase {
    func testNewTurnGetsItsOwnCompletionAndLateReminderDoesNotRewindState() {
        let now = Date()
        var gate = SessionNotificationGate()
        var event = IslandEvent(agent: "codex", sessionID: "test", phase: .completed, timestamp: now,
                                message: "Done", metadata: ["turnID":"one"])
        XCTAssertEqual(gate.next(event, now: now), .taskComplete)
        var old = event
        event.timestamp.addTimeInterval(1)
        event.metadata["turnID"] = "two"
        XCTAssertEqual(gate.next(event, now: now), .taskComplete)
        XCTAssertNil(gate.next(event, now: now))
        old.metadata["reminder"] = "true"
        XCTAssertNil(gate.next(old, now: now))
        event.phase = .working
        event.timestamp.addTimeInterval(2)
        XCTAssertNil(gate.next(event, now: now))
        XCTAssertNil(gate.next(old, now: now))
        event.phase = .completed
        event.timestamp.addTimeInterval(1)
        XCTAssertEqual(gate.next(event, now: now), .taskComplete)
    }

    func testHistoryDoesNotCountTowardRapidSubmissions() {
        var gate = SessionNotificationGate()
        var event = IslandEvent(agent: "claude", sessionID: "s", phase: .working, prompt: "old", metadata: ["initial":"true"])
        XCTAssertNil(gate.next(event))
        event.metadata = [:]
        event.prompt = "first"
        XCTAssertEqual(gate.next(event), .taskAcknowledge)
        event.prompt = "second"
        XCTAssertEqual(gate.next(event), .taskAcknowledge)
        event.prompt = "third"
        XCTAssertEqual(gate.next(event), .userSpam)
    }

    @MainActor func testNewClaudePlanAndLifetimeSurviveIdenticalUsage() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "Tests.Claude." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        let center = UsageCenter(root: home, home: home, defaults: defaults)
        center.isPreview = true
        let now = Date()
        var reading = UsageReading(provider: "claude", account: "work", windows: [.init(label:"7d", usedPercent: 45)],
                                   updatedAt: now.addingTimeInterval(-3600), validUntil: now.addingTimeInterval(-20))
        _ = center.accept(.init(source:"claude", reading:reading))
        reading.updatedAt = now
        reading.plan = "Max"
        reading.validUntil = now.addingTimeInterval(600)
        XCTAssertTrue(center.accept(.init(source:"claude", reading:reading)))
        XCTAssertEqual(center.readings.first?.plan, "Max")
        XCTAssertEqual(center.readings.first?.needsFiveHourReading, true)
        XCTAssertFalse(center.accept(.init(source:"claude", reading:reading)))
    }

    @MainActor func testRemovingScriptClearsOnlyThatSourcesAliasesAndSchedules() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "Tests.Island." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        let center = UsageCenter(root: home, home: home, defaults: defaults)
        let source = UsageSource(name: "Local")
        let account = source.id + ":work"
        center.preferences.sources = [source]
        center.preferences.accountNames = [account:"Demo", "codex:other":"Other"]
        center.preferences.menuBarProviders = [account,source.id,"codex"]
        center.sourceRefresh[source.id] = Date()
        try center.deleteSource(source)
        XCTAssertEqual(center.preferences.accountNames, ["codex:other":"Other"])
        XCTAssertEqual(center.preferences.menuBarProviders, ["codex"])
        XCTAssertNil(center.sourceRefresh[source.id])
    }
}

extension CrossFeatureTests {
    @MainActor func testFreshSampleCanRestoreOnlyExpiredShortWindowWithoutChangingPercent() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "Tests.Claude." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        let center = UsageCenter(root: home, home: home, defaults: defaults)
        center.isPreview = true
        let now = Date()
        var item = UsageReading(provider:"claude", account:"a",
            windows:[.init(label:"5h", usedPercent:30), .init(label:"7d", usedPercent:60)],
            updatedAt:now.addingTimeInterval(-19_000))
        XCTAssertTrue(center.accept(.init(source:"claude",reading:item)))
        XCTAssertEqual(center.readings.first?.windows.map(\.label), ["7d"])
        item.updatedAt = now
        XCTAssertTrue(center.accept(.init(source:"claude",reading:item)))
        XCTAssertEqual(center.readings.first?.windows.map(\.label), ["5h","7d"])
        item.windows.removeFirst()
        item.updatedAt.addTimeInterval(1)
        XCTAssertTrue(center.accept(.init(source:"claude",reading:item)))
        XCTAssertEqual(center.readings.first?.needsFiveHourReading, true)
        item.account = "b"
        XCTAssertTrue(center.accept(.init(source:"claude",reading:item)))
        XCTAssertFalse(try XCTUnwrap(center.readings.first { $0.account == "b" }).needsFiveHourReading)
    }

    func testValidRemindersDoNotChangeDeduplication() {
        let now = Date()
        var gate = SessionNotificationGate()
        var event = IslandEvent(agent:"codex",sessionID:"task",phase:.question,timestamp:now,metadata:["requestID":"a"])
        XCTAssertEqual(gate.next(event, now:now), .inputRequired)
        event.metadata["reminder"] = "true"
        XCTAssertEqual(gate.next(event, now:now.addingTimeInterval(240)), .idleReminder)
        event.metadata["requestID"] = "b"
        XCTAssertNil(gate.next(event, now:now.addingTimeInterval(241)))
        event.metadata.removeValue(forKey:"reminder")
        XCTAssertEqual(gate.next(event, now:now), .inputRequired)
    }
}
