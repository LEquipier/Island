import AppKit
import IslandCore
import XCTest
@testable import IslandApp

@MainActor final class BoardRetentionTests: XCTestCase {
    private func event(_ id: String, _ phase: IslandPhase, _ time: Date) -> IslandEvent {
        .init(agent: "codex", sessionID: id, phase: phase, timestamp: time, message: id)
    }

    func testCountsOnlyWorkAndAttentionAndNeverLeadsWithPinnedResult() async {
        let m = IslandModel(preview: true)
        let t = Date()
        m.receive(event("work", .working, t))
        m.receive(event("done", .completed, t))
        m.mutateBoard { $0.togglePin("codex:done") }
        XCTAssertEqual(SurfaceSignature(m).count, 1)
        XCTAssertEqual(SurfaceSignature(m).phase, .working)
        XCTAssertTrue(SurfaceSignature(m).unread)
        m.receive(event("wait", .waiting, t))
        XCTAssertEqual(SurfaceSignature(m).count, 2)
        XCTAssertEqual(SurfaceSignature(m).phase, .waiting)
        m.tick(t.addingTimeInterval(10_000))
        XCTAssertEqual(m.visible.count, 3)
        m.receive(event("work", .ended, t.addingTimeInterval(10001)))
        XCTAssertEqual(m.activeCount, 1)
    }

    func testUnreadMovesAtTenMinutesAndRestoresWithoutTouchingHost() async throws {
        let m = IslandModel(preview: true)
        let t = Date()
        m.receive(event("done", .completed, t))
        m.tick(t.addingTimeInterval(599))
        XCTAssertEqual(m.unread, 1)
        m.tick(t.addingTimeInterval(600))
        XCTAssertTrue(m.visible.isEmpty)
        XCTAssertEqual(m.history.map(\.id), ["codex:done"])
        XCTAssertTrue(m.archivedOnBoard.isEmpty)
        m.expand(.history)
        m.restoreOnBoard("codex:done")
        XCTAssertEqual(m.mode, .sessions)
        XCTAssertEqual(m.current?.current.message, "done")
        XCTAssertTrue(m.history.isEmpty)
        m.tick(t.addingTimeInterval(1201))
        XCTAssertEqual(m.history.count, 1)
        m.receive(event("done", .working, t.addingTimeInterval(1202)))
        XCTAssertTrue(m.history.isEmpty)
        XCTAssertEqual(m.activeCount, 1)
    }

    func testReadPeriodStartsAtReadAndFailureStaysUntilRead() async {
        let t = Date()
        let m = IslandModel(preview: true)
        m.receive(event("done", .completed, t.addingTimeInterval(-480)))
        m.receive(event("fail", .failed, t.addingTimeInterval(-8000)))
        m.mutateBoard { $0.read("codex:done", at: t) }
        m.tick(t.addingTimeInterval(29))
        XCTAssertEqual(m.visible.count, 2)
        m.tick(t.addingTimeInterval(30))
        XCTAssertEqual(m.visible.map(\.id), ["codex:fail"])
        m.mutateBoard { $0.read("codex:fail", at: t.addingTimeInterval(31)) }
        m.tick(t.addingTimeInterval(61))
        XCTAssertTrue(m.visible.isEmpty)
        XCTAssertEqual(m.history.count, 2)
    }

    func testCustomTimesAreIndependentAndChangesApplyImmediately() async {
        let m = IslandModel(preview: true)
        let t = Date()
        m.settings.readSeconds = 7
        m.settings.unreadSeconds = 60
        m.settings.failureSeconds = 120
        for (id, phase) in [("r", IslandPhase.completed), ("u", .completed), ("f", .failed)] {
            m.receive(event(id, phase, t))
        }
        m.mutateBoard { $0.read("codex:r", at:t) }
        m.tick(t.addingTimeInterval(7))
        XCTAssertEqual(m.history.map(\.id), ["codex:r"])
        m.tick(t.addingTimeInterval(60))
        XCTAssertEqual(m.visible.map(\.id), ["codex:f"])
        m.tick(t.addingTimeInterval(120))
        XCTAssertTrue(m.visible.isEmpty)
        m.settings.unreadSeconds = 0
        m.tick(t.addingTimeInterval(10000))
        XCTAssertEqual(m.visible.map(\.id), ["codex:u"])
    }

    func testHistoryCannotInterceptActionsAndIdleCanBeRestored() async {
        let m = IslandModel(preview:true)
        m.receive(event("idle", .idle, .now))
        m.receive(event("work", .working, .now))
        m.expand(.history)
        XCTAssertFalse(m.handleKey(code:m.settings.code(.jump),flags:m.settings.panelFlags))
        XCTAssertEqual(m.history.map(\.id), ["codex:idle"])
        m.restoreOnBoard("codex:idle")
        XCTAssertEqual(m.selectedID,"codex:idle")
        XCTAssertEqual(m.activeCount,1)
    }
}

extension BoardRetentionTests {
    func testSavedRetentionsMigrateAndOneSecondTimerNeedsNoTick() async throws {
        let suite = "Tests.Retention." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(Data(#"{"cleanupHours":4,"compact":true}"#.utf8), forKey:"IslandPreferences")
        prefs.set(Data(#"{"archived":{},"unread":{},"pinned":["codex:keep"],"names":{}}"#.utf8), forKey:"SessionLabels")
        let m = IslandModel(defaults:prefs)
        XCTAssertTrue(m.settings.compact)
        XCTAssertEqual(m.settings.unreadSeconds, 600)
        XCTAssertEqual(m.settings.readSeconds, 30)
        XCTAssertEqual(m.settings.failureSeconds, 0)
        m.settings.unreadSeconds = 1
        m.settings.readSeconds = 12
        m.settings.failureSeconds = 73
        m.reminder.completion = false
        m.receive(event("keep", .completed, .now))
        m.receive(event("expire", .completed, .now))
        XCTAssertEqual(m.visible.count, 2)
        try await Task.sleep(for:.milliseconds(1250))
        XCTAssertEqual(m.visible.map(\.id), ["codex:keep"])
        XCTAssertEqual(m.history.map(\.id), ["codex:expire"])
        let loaded = IslandSettings.load(from:prefs)
        XCTAssertEqual(loaded.readSeconds,12)
        XCTAssertEqual(loaded.unreadSeconds,1)
        XCTAssertEqual(loaded.failureSeconds,73)
    }

    func testLongCustomDurationStillAllowsHistoryRecovery() async {
        let m = IslandModel(preview:true)
        let t = Date()
        m.settings.cleanupHours = 0.5
        m.settings.unreadSeconds = 7200
        m.receive(event("long", .completed, t))
        m.tick(t.addingTimeInterval(7199))
        XCTAssertEqual(m.visible.count,1)
        m.tick(t.addingTimeInterval(7201))
        XCTAssertEqual(m.history.count,1)
        m.tick(t.addingTimeInterval(9010))
        XCTAssertTrue(m.history.isEmpty)
    }

    func testArchiveIsSeparateFromAutomaticHistory() async {
        let m = IslandModel(preview:true)
        let t = Date()
        m.receive(event("task", .completed, t))
        m.archiveOnBoard("codex:task")
        m.tick(t.addingTimeInterval(710))
        XCTAssertTrue(m.history.isEmpty)
        m.restoreOnBoard("codex:task")
        XCTAssertEqual(m.visible.count,1)
        XCTAssertTrue(m.archivedOnBoard.isEmpty)
    }
}
