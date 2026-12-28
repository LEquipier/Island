import AppKit
import IslandCore
import XCTest

@testable import IslandApp

@MainActor final class BoardLifecycleTests: XCTestCase {
    func testLiveChildSurvivesParentCompletionAndExpiry() async {
        let model = IslandModel(preview: true)
        let now = Date()
        var parent = IslandEvent(agent: "codex", sessionID: "root", phase: .working, timestamp: now)
        let child = IslandEvent(agent: "codex", sessionID: "sub", phase: .working, timestamp: now,
                                metadata: ["parentID":"root"])
        model.receive(parent)
        model.receive(child)
        XCTAssertEqual(model.visible.map(\.id), [parent.key])
        parent.phase = .completed
        parent.timestamp.addTimeInterval(1)
        model.receive(parent)
        XCTAssertEqual(model.activeCount, 1)
        XCTAssertEqual(model.leadingTask?.id, child.key)
        model.tick(now.addingTimeInterval(605))
        XCTAssertEqual(model.history.map(\.id), [parent.key])
        XCTAssertEqual(model.visible.map(\.id), [child.key])
        parent.phase = .working
        parent.timestamp = now.addingTimeInterval(610)
        model.receive(parent)
        XCTAssertEqual(model.visible.map(\.id), [parent.key])
        XCTAssertEqual(model.activeCount, 1)
    }

    func testRenamingSurvivesDeadlineAndCommitsToHistory() async throws {
        let model = IslandModel(preview: true)
        let now = Date()
        model.settings.unreadSeconds = 5
        model.receive(.init(agent:"codex", sessionID:"s", phase:.completed, timestamp:now))
        model.expand()
        let item = try XCTUnwrap(model.current)
        model.rename(item)
        model.editText = "Release notes"
        model.tick(now.addingTimeInterval(9))
        XCTAssertEqual(model.editingName, item.id)
        XCTAssertEqual(model.editText, "Release notes")
        XCTAssertTrue(model.history.isEmpty)
        model.commitName()
        XCTAssertEqual(model.history.first?.title, "Release notes")
    }

    func testOpenReplyIsNotTakenAwayDuringReading() async throws {
        let model = IslandModel(preview:true)
        let now = Date()
        model.receive(.init(agent:"codex", sessionID:"s", phase:.completed, timestamp:now, message:"Reply"))
        model.expand()
        let item = try XCTUnwrap(model.current)
        model.inspect(item)
        model.tick(now.addingTimeInterval(60))
        XCTAssertEqual(model.expandedDetail, item.id)
        XCTAssertEqual(model.current?.id, item.id)
        model.collapse()
        XCTAssertEqual(model.history.first?.id, item.id)
        XCTAssertTrue(model.visible.isEmpty)
    }

    func testReadingOneReplyDoesNotProtectOtherRows() async throws {
        let model = IslandModel(preview:true)
        let now = Date()
        model.settings.unreadSeconds = 10
        for id in ["first", "second"] {
            model.receive(.init(agent:"codex",sessionID:id,phase:.completed,timestamp:now,message:"content"))
        }
        model.expand()
        model.inspect(try XCTUnwrap(model.current))
        model.tick(now.addingTimeInterval(61))
        XCTAssertEqual(model.visible.count, 1)
        XCTAssertEqual(model.history.count, 1)
        model.expand(.usage)
        XCTAssertEqual(model.history.count, 2)
    }
}

extension BoardLifecycleTests {
    func testIdleHeartbeatDoesNotDismissUnreadResultsOrExtendTheirDeadline() async {
        let m = IslandModel(preview:true)
        let t = Date()
        for phase in [IslandPhase.completed, .failed] {
            let id = phase.rawValue
            m.receive(.init(agent:"codex",sessionID:id,phase:phase,timestamp:t,
                            message:"Report",metadata:["turnID":"one"]))
            m.receive(.init(agent:"codex",sessionID:id,phase:.idle,timestamp:t.addingTimeInterval(120)))
            let row = m.visible.first { $0.id == "codex:" + id }
            XCTAssertEqual(row?.phase,phase)
            XCTAssertEqual(row?.current.message,"Report")
        }
        m.tick(t.addingTimeInterval(601))
        XCTAssertEqual(m.visible.map(\.phase), [.failed])
        XCTAssertEqual(m.history.map(\.phase), [.completed])
        m.receive(.init(agent:"codex",sessionID:"failed",phase:.idle,timestamp:t.addingTimeInterval(602),
                        metadata:["turnID":"two"]))
        XCTAssertFalse(m.coordinator.board.sessions["codex:failed"]?.unread ?? true)
        XCTAssertTrue(m.visible.isEmpty)
    }

    func testReadFailureDoesNotHideANewerFailureOnRestart() async throws {
        let suite = "Tests.Result." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let t = Date()
        var labels = SessionLabels()
        labels.retainedAt = ["codex:task": t.addingTimeInterval(-600)]
        prefs.set(try JSONEncoder().encode(labels), forKey:"SessionLabels")
        let model = IslandModel(defaults:prefs)
        model.receive(.init(agent:"codex",sessionID:"task",phase:.failed,timestamp:t,
                            metadata:["initial":"true"]))
        model.tick(t.addingTimeInterval(180))
        XCTAssertEqual(model.visible.first?.phase, .failed)
        XCTAssertEqual(model.mode, .collapsed)
    }
}
