import AppKit
import IslandCore
import XCTest

@testable import IslandApp

@MainActor final class SessionOrderingTests: XCTestCase {
    private func makeBoard(_ count: Int) -> IslandModel {
        let model = IslandModel(preview: true)
        let now = Date()
        for n in 0..<count {
            model.receive(.init(agent: "codex", sessionID: "\(n)", phase: .working,
                                timestamp: now.addingTimeInterval(-Double(n))))
        }
        return model
    }

    func testSelectionPastTenStaysReachableWhenReturningFromUsage() async throws {
        let model = makeBoard(24)
        model.expand(.switcher)
        let last = try XCTUnwrap(model.visible.last?.id)
        model.select(last)
        model.expand(.usage)
        model.expand(.sessions)
        XCTAssertEqual(model.selectedID, last)
        XCTAssertTrue(model.rows.contains { $0.id == last })
        XCTAssertEqual(model.scrollID, last)
        model.collapse()
        XCTAssertEqual(model.rows.count, 10)
    }

    func testHeldOrderIncludesNewSessionsAndReleasesOnPointerExit() async {
        let model = makeBoard(4)
        model.settings.autoCollapse = false
        model.expand()
        model.hoverChanged(true)
        let now = Date()
        for n in [4, 5, 2] {
            model.receive(.init(agent: "codex", sessionID: "\(n)", phase: .working,
                                timestamp: now.addingTimeInterval(Double(n + 1))))
        }
        model.archiveOnBoard("codex:1")
        model.mutateBoard { $0.togglePin("codex:3") }
        XCTAssertEqual(model.visible.map(\.id), ["codex:0", "codex:2", "codex:3", "codex:5", "codex:4"])
        model.hoverChanged(false)
        XCTAssertEqual(model.visible.map(\.id), model.coordinator.board.visible.map(\.id))
        XCTAssertEqual(model.visible.first?.id, "codex:3")
    }

    func testPointerDoesNotReplaceKeyboardOrderInSwitcher() async {
        let model = makeBoard(3)
        model.expand(.switcher)
        model.receive(.init(agent: "codex", sessionID: "3", phase: .working))
        model.hoverChanged(true)
        model.receive(.init(agent: "codex", sessionID: "4", phase: .working,
                            timestamp: Date().addingTimeInterval(2)))
        XCTAssertEqual(model.visible.map(\.id), ["codex:0", "codex:1", "codex:2", "codex:4", "codex:3"])
        model.hoverChanged(false)
        XCTAssertNotNil(model.heldOrder)
        model.expand(.sessions)
        XCTAssertEqual(model.visible.first?.id, "codex:4")
    }
}

extension SessionOrderingTests {
    func testSwitcherOnlyReusesRowsWithUnchangedInputs() async throws {
        let m = makeBoard(5)
        m.expand(.switcher)
        let session = try XCTUnwrap(m.visible.last)
        func row() -> SessionRow { SessionRow(model: m, revision: m.panelRevision, session: session) }
        let first = row()
        m.moveSelection(1)
        XCTAssertEqual(row(), first)
        m.settings.showDetail.toggle()
        let changed = row()
        XCTAssertNotEqual(changed, first)
        m.tick(Date().addingTimeInterval(65))
        let later = row()
        XCTAssertNotEqual(later, changed)
        m.select(session.id)
        let selected = row()
        XCTAssertNotEqual(selected, later)
        m.revealKeys.toggle()
        XCTAssertNotEqual(selected, row())
        m.expand(.sessions)
        let expanded = row()
        m.revealKeys.toggle()
        XCTAssertNotEqual(expanded, row())
    }

    func testCollapsedIndicatorsTrackBoardChanges() async {
        let m = makeBoard(4)
        func check() {
            let signature = SurfaceSignature(m)
            XCTAssertEqual(signature.attention, m.visible.filter { $0.current.isAttention }.count)
            XCTAssertEqual(signature.unread, m.visible.contains { $0.unread })
            XCTAssertEqual(m.unread, m.visible.filter { $0.unread }.count)
        }
        check()
        m.receive(.init(agent: "codex", sessionID: "1", phase: .completed))
        m.receive(.init(agent: "codex", sessionID: "2", phase: .waiting))
        check()
        m.archiveOnBoard("codex:1")
        check()
        m.restoreOnBoard("codex:1")
        m.mutateBoard { $0.read("codex:1") }
        m.receive(.init(agent: "codex", sessionID: "2", phase: .ended))
        check()
    }
}

extension SessionOrderingTests {
    func testInspectingResultInSwitcherOpensReplyBeforeClearingUnread() async throws {
        let m = makeBoard(15)
        m.receive(.init(agent: "codex", sessionID: "done", phase: .completed, message: "Final reply"))
        m.expand(.switcher)
        let result = try XCTUnwrap(m.visible.last)
        XCTAssertTrue(result.unread)
        m.inspect(result)
        XCTAssertEqual(m.mode, .sessions)
        XCTAssertEqual(m.expandedDetail, result.id)
        XCTAssertEqual(m.current?.id, result.id)
        XCTAssertTrue(m.rows.contains { $0.id == result.id })
        XCTAssertEqual(m.unread, 0)
    }

    func testExpiredSessionDoesNotLeaveItsHistoryPageBehind() async {
        let m = makeBoard(0)
        m.settings.cleanupHours = 1
        m.receive(.init(agent: "codex", sessionID: "old", phase: .completed, message: "old"))
        m.receive(.init(agent: "codex", sessionID: "live", phase: .working))
        m.pageIndex = ["codex:old": 2, "codex:live": 1]
        m.tick(Date().addingTimeInterval(3700))
        XCTAssertNil(m.coordinator.board.sessions["codex:old"])
        XCTAssertEqual(m.pageIndex, ["codex:live": 1])
    }
}

extension SessionOrderingTests {
    func testArchivedParentSuppressesChildCompletionButNotRequests() async throws {
        let suite = "Tests.Archive." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let m = IslandModel(defaults: defaults)
        m.reminder.includeChildren = true
        m.settings.smartSuppression = false
        m.receive(.init(agent: "codex", sessionID: "parent", phase: .working))
        m.archiveOnBoard("codex:parent")
        var alerts = [IslandPhase]()
        m.onNotification = { e, muted in
            if !muted { alerts.append(e.phase) }
            return !muted
        }
        var child = IslandEvent(agent:"codex", sessionID:"child", phase:.completed,
                                message:"Done", metadata:["parentID":"parent"])
        m.receive(child)
        XCTAssertTrue(m.visible.isEmpty)
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertEqual(m.mode, .collapsed)
        child.phase = .waiting
        child.timestamp.addTimeInterval(1)
        m.receive(child)
        XCTAssertEqual(alerts, [.waiting])
        XCTAssertEqual(m.current?.id, child.key)
    }
}
