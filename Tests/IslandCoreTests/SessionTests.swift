import XCTest

@testable import IslandCore

private final class Replies: @unchecked Sendable {
    private var storage: [IslandReply] = []
    private let guardLock = NSLock()
    var list: [IslandReply] { guardLock.withLock { storage } }
    func capture(_ answer: IslandReply) { guardLock.withLock { storage.append(answer) } }
}

final class SessionTests: XCTestCase {
    private let time = Date(timeIntervalSince1970: 1_820_000_000)
    private func make(_ phase: IslandPhase, _ id: String = "task", _ dt: Double = 0, _ metadata: [String: String] = [:])
        -> IslandEvent
    {
        IslandEvent(
            agent: "claude", sessionID: id, phase: phase, timestamp: time.addingTimeInterval(dt), metadata: metadata)
    }
    func testPendingRequestsDoNotCrossSessions() async {
        await MainActor.run {
            let c = SessionCoordinator()
            let a = Replies()
            let b = Replies()
            let x = c.receive(make(.approval, "task", 0, ["requestID": "a"])) { a.capture($0) }
            let y = c.receive(make(.approval, "task", 1, ["requestID": "b"])) { b.capture($0) }
            XCTAssertEqual(y?.pending.count, 2)
            XCTAssertFalse(c.answer(sessionID: "claude:task", requestID: "b", .init(.allow)))
            XCTAssertFalse(c.answer(sessionID: "claude:other", requestID: "a", .init(.allow)))
            XCTAssertTrue(c.answer(sessionID: x!.id, requestID: "a", .init(.allow)))
            XCTAssertEqual(a.list, [.init(.allow)])
            XCTAssertFalse(c.answer(sessionID: x!.id, requestID: "a", .init(.allow)))
            XCTAssertEqual(b.list.count, 0)
            XCTAssertEqual(c.board.visible.first?.current.requestID, "b")
            c.cancel("b")
            XCTAssertEqual(c.awaiting, 0)
            XCTAssertFalse(c.answer(sessionID: x!.id, requestID: "b", .init(.allow)))
        }
    }
    func testLateApprovalReturnsControlToHost() async {
        await MainActor.run {
            let c = SessionCoordinator()
            let answers = Replies()
            let s = c.receive(make(.approval, "task", 0, ["requestID": "x"])) { answers.capture($0) }
            _ = c.receive(make(.working, "task", 2))
            XCTAssertEqual(c.board.visible.first?.phase, .approval)
            XCTAssertFalse(c.answer(sessionID: s!.id, requestID: "x", .init(.allowSession)))
            _ = c.receive(make(.completed, "task", 3))
            XCTAssertEqual(answers.list, [.init(.passthrough)])
            XCTAssertTrue(c.board.visible.first?.unread == true)
            XCTAssertEqual(c.awaiting, 0)
            XCTAssertFalse(c.answer(sessionID: s!.id, requestID: "x", .init(.allow)))
            _ = c.receive(make(.working, "task", 1))
            XCTAssertEqual(c.board.visible.first?.phase, .completed)
        }
    }
    func testSilentAndShutdownReleaseWithoutApproval() async {
        await MainActor.run {
            let c = SessionCoordinator()
            let replies = Replies()
            var e = make(.approval, "task", 0, ["requestID": "x"])
            e.cwd = "/tmp/ignored"
            _ = c.receive(e) { replies.capture($0) }
            c.configure { $0.rules = [.init("ignored")] }
            XCTAssertEqual(c.board.visible.count, 0)
            XCTAssertNil(c.receive(e) { replies.capture($0) })
            _ = c.receive(make(.approval, "new", 1, ["requestID": "unique"])) { replies.capture($0) }
            c.finish()
            XCTAssertEqual(replies.list.map(\.action), [.passthrough, .passthrough, .passthrough])
        }
    }
    func testFreshStartUnseenAndHistory() {
        var board = SessionBoard()
        var event = make(.completed, "a", 0, ["initial": "true"])
        event.message = "Finished."
        event.prompt = "Build the app"
        event.cwd = "/home/demo"
        board.ingest(event)
        XCTAssertFalse(board.visible[0].unread)
        board.togglePin(event.key)
        board.rename(event.key, to: "Release")
        board.ingest(make(.working, "a", 3))
        XCTAssertEqual(board.visible.first?.title, "Release")
        XCTAssertEqual(board.visible.first?.current.projectName, "demo")
        XCTAssertEqual(board.visible.first?.event.prompt, "Build the app")
        XCTAssertNil(board.visible.first?.event.metadata["initial"])
        board.ingest(make(.completed, "a", 7))
        XCTAssertEqual(board.visible.first?.history.count, 2)
        board.read(event.key)
        board.ingest(make(.completed, "a", 8))
        XCTAssertFalse(board.visible[0].unread)
        board.archive(event.key, at: time.addingTimeInterval(12))
        XCTAssertEqual(board.visible.count, 0)
        board.ingest(make(.working, "a", 15))
        XCTAssertEqual(board.visible.count, 1)
        board.expire(olderThan: time.addingTimeInterval(22))
        XCTAssertEqual(board.visible.count, 1)
        board.ingest(make(.ended, "a", 34))
        XCTAssertTrue(board.visible.isEmpty)
    }
    func testChildrenFoldButUrgentSurfaces() {
        var board = SessionBoard()
        board.ingest(make(.working, "root"))
        board.ingest(make(.working, "child", 1, ["parentID": "root"]))
        XCTAssertEqual(board.visible.map(\.id), ["claude:root"])
        XCTAssertEqual(board.children(of: "claude:root").map(\.id), ["claude:child"])
        board.ingest(make(.question, "child", 2))
        XCTAssertEqual(board.visible.map(\.id), ["claude:child", "claude:root"])
    }
    func testQuestionWizard() {
        let questions = [
            IslandQuestion(id: "1", question: "Target?", options: [.init("A"), .init("B")], allowText: false),
            IslandQuestion(
                id: "2", question: "Styles?", options: [.init("a"), .init("b"), .init("c")], multiSelect: true),
        ]
        var draft = QuestionDraft(questions: questions)
        XCTAssertNil(draft.advance())
        XCTAssertNil(draft.choose(1))
        XCTAssertEqual(draft.index, 1)
        XCTAssertNil(draft.choose(2))
        XCTAssertNil(draft.choose(0))
        XCTAssertNil(draft.choose(2))
        draft.previous()
        XCTAssertNil(draft.choose(0))
        draft.text["2"] = " green "
        XCTAssertEqual(draft.advance()?.answers, ["1": ["A"], "2": ["a", "green"]])
    }
    func testNotchAndExternalScreen() {
        let laptop = NotchGeometry(screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32)
        XCTAssertEqual(laptop.height, 33)
        XCTAssertEqual(laptop.compactWidth, 393)
        XCTAssertEqual(laptop.expandedWidth, 640)
        let display = NotchGeometry(screenWidth: 540, screenHeight: 400, physicalWidth: 0, physicalHeight: 0)
        XCTAssertEqual(display.height, 24)
        XCTAssertLessThan(display.expandedWidth, 540)
        XCTAssertLessThan(display.maximumHeight, 400)
    }
}

extension SessionTests {
    func testDeferredFilterReleasesAnAlreadyPendingApproval() async {
        await MainActor.run {
            let coordinator = SessionCoordinator()
            let log = Replies()
            coordinator.configure { $0.rules = [SessionFilter("private", field: .prompt, match: .prefix)] }
            coordinator.receive(make(.approval, "one", 0, ["requestID": "first"])) { log.capture($0) }
            var patch = make(.working, "one", 1)
            patch.prompt = "private info"
            coordinator.receive(patch)
            XCTAssertEqual(coordinator.awaiting, 0)
            XCTAssertTrue(coordinator.board.visible.isEmpty)
            XCTAssertEqual(log.list, [.init(.passthrough)])
        }
    }
    func testCancelSecondThenConfirmFirst() async {
        await MainActor.run {
            let c = SessionCoordinator()
            let log = Replies()
            c.receive(make(.approval, "one", 0, ["requestID": "a"])) { log.capture($0) }
            c.receive(make(.approval, "one", 1, ["requestID": "b"])) { log.capture($0) }
            c.cancel("b")
            XCTAssertEqual(c.board.visible.first?.current.requestID, "a")
            XCTAssertTrue(c.answer(sessionID: "claude:one", requestID: "a", .init(.allow)))
            XCTAssertEqual(c.board.visible.first?.phase, .working)
            XCTAssertEqual(log.list, [.init(.allow)])
        }
    }
    func testResolutionIsDurableAcrossReordering() async {
        await MainActor.run {
            let c = SessionCoordinator()
            let log = Replies()
            c.receive(make(.approval, "one", 1, ["requestID": "r"])) { log.capture($0) }
            c.receive(make(.idle, "one", 0, ["resolvedRequestID": "r"]))
            XCTAssertTrue(c.board.visible.first?.current.requestID == nil)
            XCTAssertFalse(c.board.visible[0].phase.interactive)
            XCTAssertEqual(c.awaiting, 0)
            XCTAssertEqual(log.list, [.init(.passthrough)])
        }
    }
    func testSwitchTurnAndDropOlderRequests() async {
        await MainActor.run {
            let c = SessionCoordinator()
            let log = Replies()
            c.receive(make(.approval, "one", 1, ["requestID": "r", "turnID": "ta"])) { log.capture($0) }
            c.receive(make(.working, "one", 2, ["turnID": "tb"]))
            XCTAssertEqual(c.awaiting, 0)
            c.receive(make(.approval, "one", 1, ["requestID": "r2", "turnID": "ta"])) { log.capture($0) }
            XCTAssertEqual(c.awaiting, 0)
            XCTAssertEqual(log.list.count, 2)
            c.receive(make(.ended, "one", 3))
            c.receive(make(.approval, "one", 2, ["requestID": "r3"])) { log.capture($0) }
            XCTAssertTrue(c.board.visible.isEmpty)
            XCTAssertEqual(c.awaiting, 0)
            XCTAssertEqual(log.list.count, 3)
        }
    }
}

extension SessionTests {
    func testBoardArchiveSurvivesProgressAndRestoresForNewTurn() throws {
        var board = SessionBoard()
        let base = Date()
        var event = IslandEvent(agent:"codex",sessionID:"a",phase:.working,timestamp:base,prompt:"hello",metadata:["turnID":"one"])
        board.ingest(event)
        board.archive(event.key, at:base)
        event.timestamp.addTimeInterval(1)
        event.tool="Edit"
        board.ingest(event)
        XCTAssertTrue(board.visible.isEmpty)
        event.phase = .completed
        event.message = "Done"
        event.timestamp.addTimeInterval(1)
        board.ingest(event)
        XCTAssertTrue(board.visible.isEmpty)
        XCTAssertEqual(board.sessions[event.key]?.history.last?.message,"Done")
        var restarted = SessionBoard(labels:board.labels)
        event.metadata["initial"]="true"
        restarted.ingest(event)
        XCTAssertTrue(restarted.visible.isEmpty)
        event.phase = .working
        event.timestamp.addTimeInterval(1)
        event.metadata=["turnID":"two"]
        restarted.ingest(event)
        XCTAssertEqual(restarted.visible.first?.id,event.key)
        XCTAssertNil(restarted.labels.archived[event.key])
    }
}
