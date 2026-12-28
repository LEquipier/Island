import XCTest
import Foundation
import IslandCore
@testable import IslandMonitor

final class TranscriptTests: XCTestCase {
    func testCodexContextPlanPatchAndChildren() throws {
        let fixture = try MonitorFixture()
        let id = UUID().uuidString
        let file = try fixture.codexFile(id)
        let payloads: [Object] = [
            ["type": "session_meta", "payload": ["id": id, "originator": "codex_desktop", "cwd": "/tmp/Example", "git": ["branch": "main"]]],
            ["type": "turn_context", "payload": ["model": "example-model", "effort": "high"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "first"]],
            ["type": "event_msg", "payload": ["type": "user_message", "message": "Implement feature"]],
            ["type": "event_msg", "payload": ["type": "token_count", "info": ["total_token_usage": ["input_tokens": 90, "output_tokens": 10], "last_token_usage": ["total_tokens": 64], "model_context_window": 128]]],
            ["type": "response_item", "payload": ["type": "function_call", "name": "update_plan", "arguments": #"{"plan":[{"step":"Build","status":"in_progress"}]}"#]],
            ["type": "response_item", "payload": ["type": "custom_tool_call", "name": "apply_patch", "input": "*** Begin Patch\n*** Update File: app.swift\n@@\n-a\n+b\n*** End Patch"]],
            ["type": "event_msg", "payload": ["type": "collab_agent_spawn_end", "new_agent_id": "child"]],
            ["type": "response_item", "payload": ["type": "reasoning", "content": "ignore"]],
            ["type": "event_msg", "payload": ["type": "task_complete", "last_agent_message": "Done."]]
        ]
        try fixture.lines(payloads).write(to: file)
        var scanner = fixture.scanner()
        let restored = scanner.poll()
        XCTAssertEqual(restored.count, 1)
        let event = try XCTUnwrap(restored.first)
        XCTAssertTrue(event.initial)
        XCTAssertEqual(event.phase, .completed)
        XCTAssertEqual(event.sessionID, id)
        XCTAssertEqual(event.prompt, "Implement feature")
        XCTAssertEqual(event.message, "Done.")
        XCTAssertEqual(event.metadata["inputTokens"], "90")
        XCTAssertEqual(event.metadata["outputTokens"], "10")
        XCTAssertEqual(event.metadata["contextPercent"], "50")
        XCTAssertEqual(event.metadata["hostBundleID"], JumpHost.codex)
        XCTAssertEqual(event.metadata["branch"], "main")
        XCTAssertEqual(event.metadata["tasks"], #"[{"status":"in_progress","title":"Build"}]"#)
        XCTAssertEqual(event.metadata["files"], #"["app.swift"]"#)
        XCTAssertEqual(event.metadata["children"], #"["child"]"#)
        XCTAssertEqual(event.model, "example-model")
        XCTAssertEqual(event.projectName, "Example")
        XCTAssertTrue(scanner.poll().isEmpty)
        XCTAssertEqual(scanner.bytesRead, 0)
    }

    func testForkedCodexKeepsIdentityWhenParentHeaderIsReplayed() throws {
        let fx = try MonitorFixture()
        let parent = UUID().uuidString
        let child = UUID().uuidString
        let file = try fx.codexFile(child)
        try fx.lines([
            ["type":"session_meta", "payload":["id": child, "session_id": parent, "parent_thread_id": parent, "cwd":"/work/child", "agent_nickname":"Tester"]],
            ["type":"session_meta", "payload":["id": parent, "cwd":"/work/parent"]],
            ["type":"event_msg", "payload":["type":"task_started"]]
        ]).write(to: file)
        var scanner = fx.scanner()
        let event = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(event.sessionID, child)
        XCTAssertEqual(event.parentKey, "codex:" + parent)
        XCTAssertEqual(event.cwd, "/work/child")
        XCTAssertEqual(event.metadata["agentNickname"], "Tester")
    }

    func testPartialUTF8AppendsAndResetOnRotation() throws {
        let fx = try MonitorFixture()
        let file = try fx.codexFile("part")
        try fx.lines([["type":"event_msg", "payload":["type":"user_message", "message":"First"]]]).write(to: file)
        var scanner = fx.scanner()
        XCTAssertEqual(scanner.poll().first?.phase, .working)
        let update = try fx.lines([["type":"event_msg", "payload":["type":"task_complete", "last_agent_message":"完成🙂"]]])
        let split = try XCTUnwrap(update.firstIndex(of: 0xF0)) + 1
        try fx.append(update.prefix(split), to: file)
        XCTAssertTrue(scanner.poll().isEmpty)
        XCTAssertEqual(scanner.bytesRead, split)
        try fx.append(update.suffix(from: split), to: file)
        let next = try XCTUnwrap(scanner.poll().first)
        XCTAssertFalse(next.initial)
        XCTAssertEqual(next.message, "完成🙂")
        XCTAssertEqual(scanner.bytesRead, update.count - split)
        try fx.lines([["type":"event_msg", "payload":["type":"task_started"]]]).write(to: file, options: [.atomic])
        let rotated = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(rotated.phase, .working)
        XCTAssertEqual(rotated.message, "")
    }

    func testHugeLinesSkipToolOutputAndCapFirstReads() throws {
        let fx = try MonitorFixture()
        let file = try fx.codexFile("huge")
        var bytes = try fx.lines([["type":"session_meta", "payload":["id":"huge","cwd":"/work"]]])
        bytes.append(Data(repeating: 120, count: 6_000_000))
        bytes.append(10)
        bytes.append(try fx.lines([
            ["type":"response_item", "payload":["type":"function_call_output","output":"ignored"]],
            ["type":"event_msg", "payload":["type":"task_complete","last_agent_message":"Visible"]]
        ]))
        try bytes.write(to: file)
        var scanner = fx.scanner()
        let event = try XCTUnwrap(scanner.poll().first)
        XCTAssertLessThan(scanner.bytesRead, 5_000_000)
        XCTAssertEqual(event.message, "Visible")
        XCTAssertEqual(event.cwd, "/work")
    }

    func testCodexCustomHomeAndOrcaSymlinksProduceOneEvent() throws {
        let fx = try MonitorFixture()
        let file = try fx.codexFile("dedup")
        try fx.lines([["type":"event_msg", "payload":["type":"task_started"]]]).write(to: file)
        for index in 0..<2 {
            let link = try fx.path("Library/Application Support/orca/codex-accounts/acct\(index)/home/sessions")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fx.home.appendingPathComponent(".codex/sessions"))
        }
        let config = try fx.path(".island/monitor-roots.json")
        try Data(#"{"codex":["~/.codex"]}"#.utf8).write(to: config)
        var scanner = fx.scanner()
        let records = scanner.poll()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(scanner.bytesRead, try Data(contentsOf: file).count)
    }

    func testLogQuestionIsReadOnlyAndToolCompletionRemovesIt() throws {
        let fx = try MonitorFixture()
        let file = try fx.path(".claude/projects/demo/q.jsonl")
        try fx.lines([
            ["type":"user","sessionId":"q","cwd":"/tmp/Unit", "message":["content":"Choose"]],
            ["type":"assistant","sessionId":"q","message":["model":"example","content":[["type":"tool_use","name":"AskUserQuestion","input":["questions":[["question":"Which?","options":[["label":"A"],["label":"B"]],"multiSelect":true]]]]]]]
        ]).write(to: file)
        var scanner = fx.scanner()
        let question = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(question.phase, .question)
        XCTAssertEqual(question.questions.first?.options.map(\.label), ["A","B"])
        XCTAssertEqual(question.questions.first?.multiSelect, true)
        XCTAssertEqual(question.metadata["jumpOnly"], "true")
        XCTAssertNil(question.requestID)
        try fx.append(fx.lines([["type":"user","message":["content":[["type":"tool_result","content":"not a new user prompt"]]]]]), to:file)
        let working = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(working.phase, .working)
        XCTAssertTrue(working.questions.isEmpty)
        XCTAssertEqual(working.prompt, "Choose")
    }

    func testClaudePlanAndTextOnlyCompletion() throws {
        var record = SessionRecord(agent:"claude", id:"plan")
        record.consume(["type":"assistant","message":["content":[["type":"tool_use","name":"ExitPlanMode","input":["plan":"# Plan"]]]]], defaultDate:Date())
        XCTAssertEqual(record.event.phase,.plan)
        XCTAssertEqual(record.event.metadata["plan"], "# Plan")
        record.consume(["type":"assistant","message":["content":[["type":"thinking","thinking":"ignored"],["type":"text","text":"Ready"]],"stop_reason":"end_turn"]], defaultDate:Date())
        XCTAssertEqual(record.event.phase,.completed)
        XCTAssertEqual(record.event.message, "Ready")
    }

    func testGeminiJSONCopilotCursorAndOpenClaw() throws {
        let fx = try MonitorFixture()
        let gemini = try fx.path(".gemini/tmp/project/chats/session-a.json")
        let projectRoot = try fx.path(".gemini/tmp/project/.project_root")
        try Data("/tmp/Unit".utf8).write(to: projectRoot)
        let object: Object = ["sessionId":"gem", "messages":[["type":"user","content":[["text":"Task"]]],["type":"gemini","model":"m","content":"Done","tokens":["input":34,"output":12]]]]
        try JSONSerialization.data(withJSONObject:object).write(to: gemini)
        try fx.lines([
            ["type":"session.start","data":["sessionId":"cop","context":["cwd":"/tmp/Unit"]]],
            ["type":"assistant.message","data":["content":"Hello"]],
            ["type":"assistant.turn_end"]
        ]).write(to: fx.path(".copilot/session-state/cop/events.jsonl"))
        let cursorID = UUID().uuidString
        try fx.lines([
            ["role":"user","message":["content":[["type":"text","text":"<user_query>fix it</user_query>"]]]],
            ["role":"assistant","message":["content":[["type":"text","text":"OK"]]]]
        ]).write(to: fx.path(".cursor/projects/prj/agent-transcripts/\(cursorID)/\(cursorID).jsonl"))
        try fx.lines([
            ["type":"session","id":"claw","cwd":"/tmp/Unit"],
            ["type":"message","message":["role":"user","content":"Hi"]],
            ["type":"message","message":["role":"assistant","content":[["type":"text","text":"ok"]],"stopReason":"stop"]]
        ]).write(to: fx.path(".openclaw/agents/test/sessions/claw.jsonl"))
        var scanner = fx.scanner()
        let items = scanner.poll()
        XCTAssertEqual(items.count,4)
        XCTAssertTrue(items.allSatisfy { $0.phase == .completed })
        let gem = try XCTUnwrap(items.first { $0.agent == "gemini" })
        XCTAssertEqual(gem.metadata["inputTokens"],"34")
        XCTAssertEqual(gem.cwd, "/tmp/Unit")
        XCTAssertEqual(items.first { $0.agent == "cursor" }?.prompt,"fix it")
        XCTAssertEqual(items.first { $0.agent == "openclaw" }?.sessionID,"claw")
        XCTAssertEqual(items.first { $0.agent == "copilot" }?.message,"Hello")
    }

    func testCompressedDshWhenDecoderAvailable() throws {
        guard let executable = MonitorCommand.executable(["/usr/bin/zstd", "/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"]) else {
            throw XCTSkip("Optional zstd CLI not installed.")
        }
        let fx = try MonitorFixture()
        let plain = try fx.path("fixture.jsonl")
        try fx.lines([
            ["type":"session","id":"dsh","cwd":"/dev/Unit"],
            ["type":"model/selection","data":["model":"m"]],
            ["type":"user/message","data":["source":["kind":"user"],"content":[["type":"text","text":"Real question"]]]],
            ["type":"user/message","data":["source":["kind":"skill-catalog"],"content":[["type":"text","text":"ignore me"]]]],
            ["type":"assistant/message","data":["message":["content":[["type":"text","text":"Answer"]]],"usage":["inputTokens":99,"outputTokens":31]]],
            ["type":"turn/end","data":["reason":["kind":"completed"]]]
        ]).write(to: plain)
        let result = try XCTUnwrap(MonitorCommand.run(executable,["-q","-c","--",plain.path]))
        XCTAssertEqual(result.status, 0)
        try result.output.write(to: fx.path(".dsh/sessions/aa/bb/item.zstd"))
        var scanner = fx.scanner()
        let event = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(event.agent, "dsh")
        XCTAssertEqual(event.phase,.completed)
        XCTAssertEqual(event.prompt,"Real question")
        XCTAssertEqual(event.message,"Answer")
        XCTAssertEqual(event.metadata["inputTokens"],"99")
    }

    func testSecretsAndBoilerplateNeverAppearOnCards() {
        let header = "Authorization: Bearer"
        let raw = "curl -H '\(header) secretVALUE' --api-key=abcDEF https://user:password@example.test"
        let redacted = MonitorText.clean(raw)
        for fragment in ["secretVALUE","abcDEF","user:password"] { XCTAssertFalse(redacted.contains(fragment)) }
        XCTAssertEqual(MonitorText.prompt("# AGENTS.md instructions\nignore"),"")
        XCTAssertEqual(MonitorText.prompt("<environment_context>\nfoo"),"")
        XCTAssertEqual(MonitorText.prompt("# Context from my IDE:\nfoo\n## My request for Codex:\nfix tests"),"fix tests")
    }

    func testStopDisablesCallbacksAndNeverHoldsAResponder() async throws {
        let fx = try MonitorFixture()
        let file = try fx.codexFile("stream")
        try fx.lines([["type":"event_msg","payload":["type":"task_started"]]]).write(to: file)
        let monitor = SessionMonitor(home:fx.home,root:fx.root,options:.init(processDiscovery:false))
        let first = expectation(description:"first snapshot")
        let next = expectation(description:"incremental update")
        monitor.start { event, responder in
            XCTAssertNil(responder)
            if event.initial && event.phase == .working { first.fulfill() }
            if !event.initial && event.phase == .completed { next.fulfill() }
        }
        await fulfillment(of:[first],timeout:3)
        try fx.append(fx.lines([["type":"event_msg","payload":["type":"task_complete","last_agent_message":"done"]]]), to:file)
        await fulfillment(of:[next], timeout:6)
        monitor.stop()
        let snapshot = await monitor.snapshot()
        XCTAssertEqual(snapshot.first?.phase, .completed)
    }
}
