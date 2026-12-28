import AppKit
import IslandCore
import XCTest
@testable import IslandApp

@MainActor final class ActivityMotionTests: XCTestCase {
    func testDistinctStateFramesAndCaching() async throws {
        XCTAssertEqual(PetActivity(phase: .working, tool: "reasoning"), .thinking)
        XCTAssertEqual(PetActivity(phase: .working, tool: "apply_patch"), .writing)
        XCTAssertEqual(PetActivity(phase: .working, tool: "mcp__demo__write_file"), .writing)
        XCTAssertEqual(PetActivity(phase: .working, tool: "exec_command"), .command)
        XCTAssertEqual(PetActivity(phase: .approval, tool: "Bash"), .approval)
        XCTAssertEqual(PetActivity(phase: .question, tool: ""), .waiting)
        var firstFrames = Set<Data>()
        for activity in [PetActivity.thinking, .writing, .command, .approval] {
            let frames = PetArtwork.frames(for: activity)
            let pixels = try frames.map { try XCTUnwrap($0.dataProvider?.data) as Data }
            XCTAssertGreaterThan(Set(pixels).count, 1)
            firstFrames.insert(pixels[0])
            XCTAssertTrue(frames[0] === PetArtwork.frames(for: activity)[0])
        }
        XCTAssertEqual(firstFrames.count, 4)
    }

    func testToolCompletionUpdatesCollapsedPetWithoutChangingTheToolLabel() async {
        let model = IslandModel(preview: true)
        var e = IslandEvent(agent:"claude",sessionID:"work",phase:.working,tool:"Bash")
        model.receive(e)
        let active = SurfaceSignature(model)
        e.metadata["hookEvent"] = "PostToolUse"
        model.receive(e)
        XCTAssertNotEqual(SurfaceSignature(model),active)
        XCTAssertTrue(e.activityTool.isEmpty)
    }

    func testEachCompletionKeepsItsOwnElapsedTimeAndIgnoresLateDuplicates() async {
        let t = Date()
        var board = SessionBoard()
        func send(_ phase: IslandPhase, _ offset: Double, turn: String, hook: String = "") {
            board.ingest(.init(agent:"codex",sessionID:"s",phase:phase,timestamp:t.addingTimeInterval(offset),
                               message:phase == .completed ? "Result" : "",metadata:["turnID":turn,"hookEvent":hook]))
        }
        send(.working, 0, turn:"a",hook:"UserPromptSubmit")
        send(.working, 35, turn:"a")
        send(.completed, 75, turn:"a")
        send(.completed, 89, turn:"a")
        send(.started, 1000, turn:"b")
        send(.approval, 1002, turn:"b")
        send(.completed, 1009, turn:"b")
        XCTAssertEqual(board.visible.first?.history.compactMap(\.turnDurationLabel),["1m 15s","9s"])
        send(.completed, 1012, turn:"c")
        XCTAssertNil(board.visible.first?.current.turnDurationLabel)
    }

    func testCompletionStampAutoDismissesAndDoesNotEraseTheResult() async throws {
        let suite = "Tests.Activity." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let model = IslandModel(defaults:defaults)
        model.reminder.dwell = 0.15
        model.receive(.init(agent:"codex",sessionID:"s",phase:.working,timestamp:Date().addingTimeInterval(-3)))
        model.receive(.init(agent:"codex",sessionID:"s",phase:.completed,message:"Done"))
        XCTAssertEqual(model.mode,.completion)
        XCTAssertEqual(model.current?.current.turnDurationLabel,"≈3s")
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(model.mode,.collapsed)
        XCTAssertEqual(model.unread,1)
    }
}
