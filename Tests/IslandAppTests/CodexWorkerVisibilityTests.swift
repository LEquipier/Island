import Foundation
import IslandCore
import XCTest
@testable import IslandApp
@testable import IslandIntegrations

@MainActor final class CodexWorkerVisibilityTests: XCTestCase {
    private let worker = "Consolidate the supplied rollout summaries into " + "\u{60}memory_summary.md\u{60} so another\nagent understands the user."

    private func hook(_ fields: [String: Any]) throws -> IslandEvent {
        let input = fields.merging(["session_id": "sample"]) { value, _ in value }
        let payload = try HookPayload.parse(JSONSerialization.data(withJSONObject: input), source: "codex",
            root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        return try XCTUnwrap(payload.events.first)
    }

    func testMemoryWorkerDoesNotOccupyTheBoardOrRefreshIdleTime() async throws {
        let m = IslandModel(preview: true)
        let old = Date().addingTimeInterval(-3600)
        m.settings.autoHide = true
        m.lastActivity = old
        let prompt = try hook(["hook_event_name":"UserPromptSubmit", "prompt":worker])
        m.receive(prompt)
        let command = try hook(["hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":["command":"python3 -"]])
        m.receive(command)
        m.tick(Date().addingTimeInterval(4 * 3600))
        XCTAssertTrue(m.visible.isEmpty)
        XCTAssertTrue(m.history.isEmpty)
        XCTAssertEqual(m.activeCount, 0)
        XCTAssertNil(m.leadingTask)
        XCTAssertEqual(m.lastActivity, old)
        XCTAssertTrue(m.hiddenIdle)
        XCTAssertTrue(m.archivedOnBoard.isEmpty)
        m.settings.silence.remove(.memoryPrompt)
        XCTAssertEqual(m.visible.first?.id, command.key)
        m.settings.silence.insert(.memoryPrompt)
        XCTAssertEqual(m.activeCount, 0)
    }

    func testLateFirstPromptHidesAnExistingToolRow() async throws {
        let m = IslandModel(preview: true)
        var prompt = try hook(["hook_event_name":"UserPromptSubmit", "prompt":worker])
        prompt.timestamp.addTimeInterval(-2)
        m.receive(try hook(["hook_event_name":"PreToolUse","tool_name":"Bash"]))
        XCTAssertEqual(m.activeCount, 1)
        m.receive(prompt)
        XCTAssertTrue(m.visible.isEmpty)
        m.receive(try hook(["hook_event_name":"Stop","last_assistant_message":"Done"]))
        XCTAssertTrue(m.visible.isEmpty)
        XCTAssertTrue(m.history.isEmpty)
        XCTAssertEqual(m.unread, 0)
    }

    func testWorkerIdentityWithoutPrompt() async throws {
        for fields: [String:Any] in [
            ["thread_title":worker],
            ["agent_role":"memory_consolidation"],
            ["cwd":"/tmp/home/.codex/memories_v2/rollout_summaries"],
            ["cwd":"/tmp/Library/Application Support/orca/codex-accounts/00000000-0000-4000-8000-000000000001/home/memories_v2"]
        ] {
            let m = IslandModel(preview:true)
            m.receive(try hook(fields.merging(["hook_event_name":"PreToolUse","tool_name":"Bash"]) { a, _ in a }))
            XCTAssertTrue(m.visible.isEmpty, "\(fields.keys)")
        }
    }

    func testOrdinaryCodeAndQuotedInstructionsStayVisible() async {
        let m = IslandModel(preview: true)
        for (agent, prompt) in [("codex","Explain: " + worker), ("codex","Consolidate the supplied rollout summaries into my report"),
                                ("claude",worker), ("codex","Build the index for memory_summary.md")] {
            m.receive(.init(agent:agent,sessionID:UUID().uuidString,phase:.working,
                            cwd:"/tmp/example/memories_v2",prompt:prompt,tool:"Bash",command:"python3 -"))
        }
        m.receive(.init(agent:"codex",sessionID:"normal",phase:.working,
                        cwd:"/tmp/home/.codex/memories_v2-project",prompt:"Run tests"))
        m.tick(Date().addingTimeInterval(4 * 3600))
        XCTAssertEqual(m.activeCount, 5)
    }
}
