import Foundation
import XCTest

@testable import IslandCore

final class IndexRegressionTests: XCTestCase {
    private func baseline(_ board: SessionBoard) -> [IslandSession] {
        board.sessions.values.filter { entry in
            if board.isFiltered(entry) { return false }
            if let parent = entry.current.parentKey, !entry.current.isAttention, let item = board.sessions[parent],
                !board.isFiltered(item)
            {
                return false
            }
            return true
        }.sorted(by: ordered)
    }
    private func ordered(_ a: IslandSession, _ b: IslandSession) -> Bool {
        func rank(_ s: IslandSession) -> Int {
            if s.phase.interactive { return 0 }
            if s.phase == .waiting { return 1 }
            if s.pinned { return 2 }
            if s.phase.active { return 3 }
            return s.unread ? 4 : 5
        }
        let left = rank(a)
        let right = rank(b)
        return left == right
            ? (a.lastActivity == b.lastActivity ? a.id < b.id : a.lastActivity > b.lastActivity) : left < right
    }
    func testIndexedOrderMatchesFullRebuild() {
        let stamp = Date(timeIntervalSince1970: 1_820_000_000)
        var value: UInt64 = 39
        func pick(_ maximum: Int) -> Int {
            value = value &* 6_364_136_223_846_793_005 &+ 1
            return Int((value >> 30) % UInt64(maximum))
        }
        var board = SessionBoard()
        board.capacity = 32
        for n in 1...1700 {
            let no = pick(64)
            let id = String(no)
            let key = "codex:" + id
            let time = stamp.addingTimeInterval(Double(n))
            switch pick(23) {
            case 0: board.read(key)
            case 1: board.togglePin(key)
            case 2: board.rules = board.rules.isEmpty ? [.init("hidden")] : []
            case 3: board.archive(key, at: time)
            case 4: board.restore(key)
            case 5: board.expire(olderThan: time.addingTimeInterval(-55))
            case 6: board.forget(key)
            case 7: board.rename(key, to: "work")
            case 8: board.hiddenHosts = board.hiddenHosts.isEmpty ? ["editor"] : []
            case 9: board.presets = board.presets.isEmpty ? Set(SilencePreset.allCases) : []
            case 10:
                if let token = board.sessions[key]?.pending.last?.requestID {
                    _ = board.resolve(token, resumed: pick(2) == 1)
                }
            default:
                var metadata = ["hostBundleID": no % 5 == 0 ? "editor" : "terminal", "turnID": String(n / 200)]
                if no >= 18 { metadata["parentID"] = String(pick(18)) }
                let phase = IslandPhase.allCases[pick(IslandPhase.allCases.count)]
                if phase.interactive { metadata["requestID"] = "req-" + String(n) }
                let event = IslandEvent(
                    agent: "codex", sessionID: id, phase: phase,
                    timestamp: pick(6) == 1 ? time.addingTimeInterval(-100) : time,
                    cwd: no % 7 == 0 ? "/projects/hidden" : "/projects/code",
                    prompt: no % 9 == 0 ? "## Memory Writing Agent" : "测试性会话记录", metadata: metadata)
                board.ingest(event, interactive: phase.interactive)
            }
            if n % 10 == 0 {
                let reference = baseline(board)
                XCTAssertEqual(board.visible, reference, "event \(n)")
                XCTAssertEqual(Set(board.visible.map(\.id)).count, board.visible.count)
                let held = ["codex:1", "codex:11", "codex:0", "codex:4", "codex:3", "codex:24"]
                let fixed = held.compactMap { key in reference.first { $0.id == key } }
                let appended = reference.filter { !held.contains($0.id) }
                XCTAssertEqual(board.visible(holding: held + held), fixed + appended, "held at event \(n)")
                for owner in ["codex:0", "codex:1", "codex:9", "codex:17"] {
                    let list = board.sessions.values.filter { $0.current.parentKey == owner && !board.isFiltered($0) }
                        .sorted(by: ordered)
                    XCTAssertEqual(board.children(of: owner), list)
                }
            }
        }
    }
    func testIDTracksEventEdits() {
        var session = IslandSession(event: .init(agent: "Codex", sessionID: "start", phase: .working))
        XCTAssertEqual(session.id, "codex:start")
        session.event.agent = "Claude"
        session.event.sessionID = "next"
        XCTAssertEqual(session.id, "claude:next")
        session.event = .init(agent: "Gemini", sessionID: "end", phase: .completed)
        XCTAssertEqual(session.id, session.event.key)
    }
    func testTitleAndFilterCacheUpdatesAfterLatePrompt() {
        var board = SessionBoard()
        let time = Date()
        let e = IslandEvent(agent: "codex", sessionID: "t", phase: .working, timestamp: time)
        board.ingest(e)
        var late = e
        late.timestamp = time.addingTimeInterval(-10)
        late.prompt = "  \n  项目状态  \n与标题无关的长文"
        board.ingest(late)
        XCTAssertEqual(board.visible.first?.title, "项目状态")
        board.rules = [.init("项目状态", field: .prompt)]
        XCTAssertTrue(board.visible.isEmpty)
        board.rules = []
        XCTAssertEqual(board.visible.first?.title, "项目状态")
        board.ingest(.init(agent: "codex", sessionID: "t", phase: .ended))
        XCTAssertTrue(board.visible.isEmpty)
    }
    func testWordBoundaryAndGraphemeRewriting() {
        XCTAssertEqual(" \t\n\r\n测试 👩🏽‍💻\n下一行".oneLine, "测试 👩🏽‍💻")
        XCTAssertEqual("a\rb\u{2028}c".oneLine, "a")
        XCTAssertEqual(String(repeating: "蛋", count: 2000).oneLine.count, 1000)
    }
}

extension IndexRegressionTests {
    func testCompletedTurnsStayDistinctAcrossOutOfOrderPayloadCompleteness() {
        var b = SessionBoard()
        b.ingest(
            .init(
                agent: "codex", sessionID: "x", phase: .completed, message: "first",
                metadata: ["turnID": "1", "files": "[\"one\"]"]))
        b.read("codex:x")
        b.ingest(
            .init(agent: "codex", sessionID: "x", phase: .completed, metadata: ["turnID": "2", "files": "[\"two\"]"]))
        XCTAssertTrue(b.visible[0].unread)
        b.ingest(.init(agent: "codex", sessionID: "x", phase: .completed, message: "second", metadata: ["turnID": "2"]))
        XCTAssertEqual(b.visible[0].history.map(\.message), ["first", "second"])
        XCTAssertEqual(b.visible[0].history.last?.metadata["files"], "[\"two\"]")
    }
}

extension IndexRegressionTests {
    func testBodylessCompletionDoesNotEraseFinalResultOrLeakItIntoANewTurn() {
        var board = SessionBoard()
        var final = IslandEvent(
            agent: "codex", sessionID: "s", phase: .completed,
            prompt: "summarize", message: "complete report", metadata: ["turnID": "1"])
        board.ingest(final)
        board.read(final.key)
        final.timestamp.addTimeInterval(0.1)
        final.message = ""
        final.prompt = ""
        final.metadata = [:]
        board.ingest(final)
        XCTAssertEqual(board.sessions[final.key]?.current.message, "complete report")
        XCTAssertEqual(board.sessions[final.key]?.history.count, 1)
        XCTAssertFalse(board.sessions[final.key]?.unread ?? true)
        final.timestamp.addTimeInterval(0.1)
        final.metadata = ["turnID": "2"]
        board.ingest(final)
        XCTAssertEqual(board.sessions[final.key]?.current.message, "")
        XCTAssertEqual(board.sessions[final.key]?.history.count, 2)
        final.message = "second"
        board.ingest(final)
        final.prompt = "unrelated"
        final.message = ""
        board.ingest(final)
        XCTAssertEqual(board.sessions[final.key]?.current.message, "")
    }
}
