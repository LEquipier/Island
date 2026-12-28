import XCTest
import Foundation
import IslandCore
@testable import IslandMonitor

final class DesktopSourceTests: XCTestCase {
    func testClaudeDesktopAndCLIUseOneIDAndRetainMatchingMetadata() throws {
        let fx = try MonitorFixture()
        let desktop = "local_" + UUID().uuidString
        let cli = UUID().uuidString
        let sidecar = try fx.path("Library/Application Support/Claude/claude-code-sessions/a/b/\(desktop).json")
        let index:Object = ["sessionId":desktop,"cliSessionId":cli,"cwd":"/tmp/Unit","title":"Desktop test",
                            "lastActivityAt":fx.milliseconds,"completedTurns":1,"model":"sample"]
        try JSONSerialization.data(withJSONObject:index).write(to:sidecar)
        try fx.lines([
            ["type":"user","sessionId":cli,"message":["content":"Prompt"]],
            ["type":"assistant","sessionId":cli,"message":["content":[["type":"text","text":"Done"]],"stop_reason":"end_turn"]]
        ]).write(to: fx.path(".claude/projects/sample/\(cli).jsonl"))
        var scanner = fx.scanner()
        let items = scanner.poll()
        XCTAssertEqual(items.count,1)
        let result = try XCTUnwrap(items.first)
        XCTAssertEqual(result.sessionID,cli)
        XCTAssertEqual(result.title,"Desktop test")
        XCTAssertEqual(result.message,"Done")
        XCTAssertEqual(result.metadata["hostBundleID"],JumpHost.claude)
        XCTAssertEqual(result.metadata["desktop_session_id"],desktop)
        XCTAssertEqual(result.metadata["claudeMode"],"code")
        XCTAssertEqual(result.model,"sample")
        XCTAssertEqual(result.cwd,"/tmp/Unit")
        XCTAssertNil(JumpHost.existingLink(for:result,bundle:JumpHost.claude))
        XCTAssertTrue(scanner.poll(rediscover: true).isEmpty)
        XCTAssertEqual(scanner.bytesRead, 0)
        let waiting = try fx.path("Library/Application Support/Claude/claude-code-sessions/a/b/waiting-input/\(desktop).json")
        try Data("{}".utf8).write(to:waiting)
        let waitingState = scanner.poll(rediscover:true)
        XCTAssertEqual(waitingState.first?.phase,.waiting)
        XCTAssertTrue(scanner.poll(rediscover: true).isEmpty)
        XCTAssertEqual(scanner.bytesRead, 0)
        try FileManager.default.removeItem(at: waiting)
        XCTAssertEqual(scanner.poll(rediscover: true).first?.phase, .completed)
    }

    func testClaudeCoworkMetadataOnlyAndArchive() throws {
        let fx = try MonitorFixture()
        let id = "local_" + UUID().uuidString
        let file = try fx.path("Library/Application Support/Claude/local-agent-mode-sessions/a/b/\(id).json")
        var entry:Object = ["sessionId":id,"title":"Audit","lastActivityAt":fx.milliseconds,"status":"running"]
        try JSONSerialization.data(withJSONObject:entry).write(to:file)
        var scanner = fx.scanner()
        let event = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(event.metadata["claudeMode"],"cowork")
        XCTAssertEqual(event.phase,.working)
        entry["isArchived"] = true
        try JSONSerialization.data(withJSONObject:entry).write(to:file,options:.atomic)
        XCTAssertEqual(scanner.poll().first?.phase,.ended)
        XCTAssertTrue(scanner.trackedEvents.isEmpty)
    }

    func testKimiLegacyAndCurrentWireFormats() throws {
        let fx = try MonitorFixture()
        let old = try fx.path(".kimi/sessions/workspace/legacy/wire.jsonl")
        try fx.lines([
            ["timestamp":fx.milliseconds-4000,"message":["type":"TurnBegin","payload":["user_input":"Try this"]]],
            ["timestamp":fx.milliseconds-2000,"message":["type":"ContentPart","payload":["type":"text","text":"Fixture answer"]]],
            ["timestamp":fx.milliseconds-1000,"message":["type":"StatusUpdate","payload":["context_usage":0.4,"token_usage":["input_other":150,"input_cache_read":30,"output":60]]]],
            ["timestamp":fx.milliseconds,"message":["type":"TurnEnd"]]
        ]).write(to:old)
        let folder = ".kimi-code/sessions/project/session_test"
        try JSONSerialization.data(withJSONObject:["workDir":"/tmp/Unit","title":"Kimi example"]).write(to:fx.path(folder + "/state.json"))
        try fx.lines([
            ["type":"turn.prompt","input":[["type":"text","text":"Begin"]],"time":fx.milliseconds-4000],
            ["type":"context.append_message","message":["role":"user","content":[["type":"text","text":"Begin"]]],"time":fx.milliseconds-3000],
            ["type":"context.append_loop_event","event":["type":"content.part","part":["type":"think","text":"ignore"]]],
            ["type":"context.append_loop_event","event":["type":"content.part","part":["type":"text","text":"Done"]]],
            ["type":"usage.record","model":"kimi-local","usage":["inputOther":50,"inputCacheRead":44,"output":60],"usageScope":"turn","time":fx.milliseconds-1000],
            ["type":"turn.end","time":fx.milliseconds]
        ]).write(to:fx.path(folder + "/agents/main/wire.jsonl"))
        try fx.lines([
            ["type":"turn.prompt","input":"Subtask"],
            ["type":"context.append_loop_event","event":["type":"tool.call","name":"ReadFile","args":["path":"fixture.swift"]]]
        ]).write(to:fx.path(folder + "/agents/helper/wire.jsonl"))
        try fx.lines([["type":"session.created","time":fx.milliseconds-4500]]).write(to:fx.path(".kimi-code/server/events/session_test.jsonl"))
        var scanner = fx.scanner()
        let items = scanner.poll()
        XCTAssertEqual(items.count,3)
        let legacy = try XCTUnwrap(items.first { $0.sessionID == "legacy" })
        XCTAssertEqual(legacy.phase,.completed)
        XCTAssertEqual(legacy.message,"Fixture answer")
        XCTAssertEqual(legacy.metadata["contextPercent"],"40")
        XCTAssertEqual(legacy.metadata["inputTokens"],"180")
        XCTAssertEqual(legacy.metadata["outputSpeed"],"20.0")
        let main = try XCTUnwrap(items.first { $0.sessionID == "session_test" })
        XCTAssertEqual(main.agent,"kimicode")
        XCTAssertEqual(main.metadata["hostBundleID"],"com.kimi.code.desktop")
        XCTAssertEqual(main.phase,.completed)
        XCTAssertEqual(main.message,"Done")
        XCTAssertEqual(main.prompt,"Begin")
        XCTAssertEqual(main.title,"Kimi example")
        XCTAssertEqual(main.cwd,"/tmp/Unit")
        XCTAssertEqual(main.metadata["inputTokens"],"94")
        XCTAssertEqual(main.metadata["outputSpeed"],"20.0")
        XCTAssertEqual(JumpHost.existingLink(for:main,bundle:JumpHost.kimiCode)?.absoluteString,"kimi-code://sessions/session_test")
        XCTAssertEqual(items.first { $0.parentKey == main.key }?.tool,"ReadFile")
    }

    func testWorkBuddyStandaloneCallsAndActiveStatus() throws {
        let fx = try MonitorFixture()
        let id = UUID().uuidString
        let file = try fx.path(".workbuddy/projects/example/\(id).jsonl")
        try fx.lines([
            ["type":"session-meta","sessionId":id,"cwd":"/tmp/Example"],
            ["type":"message","role":"user","content":[["type":"input_text","text":"<system-reminder>ignored</system-reminder><user_query>Implement</user_query>"]]],
            ["type":"ai-title","aiTitle":"WorkBuddy fixture"],
            ["type":"function_call","name":"Edit","arguments":#"{"file_path":"App.swift"}"#],
            ["type":"function_call_result","output":"ignore"],
            ["type":"message","role":"assistant","content":[["type":"output_text","text":"Change complete"]],"providerData":["requestModelName":"example"],"status":"completed"]
        ]).write(to:file)
        var scanner = fx.scanner()
        let item = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(item.agent,"workbuddy")
        XCTAssertEqual(item.phase,.completed)
        XCTAssertEqual(item.prompt,"Implement")
        XCTAssertEqual(item.message,"Change complete")
        XCTAssertEqual(item.metadata["files"],#"["App.swift"]"#)
        XCTAssertEqual(item.model,"example")
        XCTAssertEqual(item.title,"WorkBuddy fixture")
        XCTAssertEqual(JumpHost.existingLink(for:item,bundle:"com.tencent.workbuddy.mac")?.absoluteString,"workbuddy://chat/" + id)
    }

    func testQwenWorkLegacyIndexAndHarness() throws {
        let fx = try MonitorFixture()
        try fx.lines([
            ["type":"user","sessionId":"legacy","message":["content":"<system-reminder>ignore</system-reminder>Question"]],
            ["type":"assistant","message":["model":"example","content":[["type":"text","text":"Answer"]],"usage":["input_tokens":100,"output_tokens":32],"stop_reason":"end_turn"]]
        ]).write(to:fx.path(".qwenworkcn/projects/problem/legacy.jsonl"))
        try fx.database("Library/Application Support/QwenWorkCN/data/agents.db",sql:"""
            CREATE TABLE chats(id TEXT,title TEXT,cwd TEXT,updated_at INTEGER,deleted_at INTEGER);
            CREATE TABLE sub_chats(id TEXT,chat_id TEXT,session_id TEXT);
            INSERT INTO chats VALUES('parent-key','Project fixture','/tmp/Test',\(fx.milliseconds),NULL);
            INSERT INTO sub_chats VALUES('sub-id','parent-key','legacy');
            """)
        try fx.database(".qwenworkcn/.harness/flash-cli/qwenwork/qwenwork.db",sql:"""
            CREATE TABLE session(id TEXT, directory TEXT, title TEXT, time_updated INTEGER);
            CREATE TABLE message(session_id TEXT,id TEXT,time_created INTEGER,data TEXT);
            CREATE TABLE part(message_id TEXT,session_id TEXT,time_created INTEGER,data TEXT);
            INSERT INTO session VALUES('new','/tmp/Unit','Native',\(fx.milliseconds));
            INSERT INTO message VALUES('new','id_1',2,'{"role":"assistant","time":{"created":\(fx.milliseconds-5000),"completed":\(fx.milliseconds)},"tokens":{"input":100,"output":50}}');
            INSERT INTO part VALUES('id_1','new',3,'{"type":"text","text":"Harness reply"}');
            """)
        var scanner = fx.scanner()
        let events = scanner.poll()
        XCTAssertEqual(events.count,2)
        XCTAssertTrue(events.allSatisfy { $0.agent == "qwenwork" })
        let legacy = try XCTUnwrap(events.first { $0.sessionID == "legacy" })
        XCTAssertEqual(legacy.title,"Project fixture")
        XCTAssertEqual(legacy.metadata["desktopSubID"],"sub-id")
        XCTAssertEqual(legacy.cwd,"/tmp/Test")
        XCTAssertEqual(legacy.prompt,"Question")
        XCTAssertEqual(legacy.message,"Answer")
        XCTAssertEqual(legacy.metadata["inputTokens"],"100")
        let current = try XCTUnwrap(events.first { $0.sessionID == "new" })
        XCTAssertEqual(current.message,"Harness reply")
        XCTAssertEqual(current.metadata["outputSpeed"],"10.0")
    }

    func testDoubaoWorkAndNestedTask() throws {
        let fx = try MonitorFixture()
        let root = "Library/Application Support/DoubaoWork/Default/.doubaowork/agent_mode/workspace/.sessions/thread-1"
        try fx.lines([
            ["role":"user","content":"Which version?"],
            ["role":"assistant","content":[["type":"text","text":"Version 1."]]]
        ]).write(to:fx.path(root + "/trajectory.jsonl"))
        try fx.lines([
            ["role":"user","content":"Check"]
        ]).write(to:fx.path(root + "/agents/worker/trajectory.jsonl"))
        var scanner = fx.scanner()
        let items = scanner.poll()
        XCTAssertEqual(items.count,2)
        let main = try XCTUnwrap(items.first { $0.parentKey == nil })
        XCTAssertEqual(main.agent,"doubaowork")
        XCTAssertEqual(main.message,"Version 1.")
        XCTAssertEqual(main.metadata["host"],"Doubao Work")
        XCTAssertEqual(items.first { $0.parentKey != nil }?.parentKey,main.key)
        XCTAssertNil(main.metadata["outputSpeed"])
    }

    func testWindsurfAndTraePlainExports() throws {
        let fx = try MonitorFixture()
        try fx.lines([
            ["status":"done","type":"user_input","user_input":["user_response":"Add file"]],
            ["status":"done","type":"code_action","code_action":["path":"/tmp/new.swift","new_content":"ignore"]],
            ["status":"done","type":"planner_response","planner_response":["response":"File added."]]
        ]).write(to:fx.path(".windsurf/transcripts/trajectory-id.jsonl"))
        try fx.lines([["intent":"Review a project"]]).write(to:fx.path(".trae-cn/memory/projects/demo/2026-01-01/session_memory_abc123.jsonl"))
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd"
        try fx.lines([
            ["type":"session_meta","payload":["id":"trae-session","cwd":"/tmp/Unit"]],
            ["type":"event_msg","payload":["type":"task_started"]]
        ]).write(to:fx.path(".trae/cli/sessions/" + formatter.string(from:fx.time) + "/rollout-test.jsonl"))
        var scanner = fx.scanner()
        let items = scanner.poll()
        XCTAssertEqual(items.count,3)
        let wind = try XCTUnwrap(items.first { $0.agent == "windsurf" })
        XCTAssertEqual(wind.sessionID,"trajectory-id")
        XCTAssertEqual(wind.metadata["files"],#"["/tmp/new.swift"]"#)
        XCTAssertEqual(wind.prompt,"Add file")
        XCTAssertEqual(wind.message,"File added.")
        let trae = try XCTUnwrap(items.first { $0.sessionID == "abc123" })
        XCTAssertEqual(trae.title,"Review a project")
        XCTAssertEqual(trae.phase,.idle)
        XCTAssertEqual(trae.metadata["hostBundleID"],"cn.trae.app")
        XCTAssertEqual(items.first { $0.sessionID == "trae-session" }?.phase,.working)
    }

    func testAntigravityReadsOnlySummaryHints() throws {
        let fx = try MonitorFixture()
        try fx.database(".gemini/antigravity/conversation_summaries.db",sql:"""
            CREATE TABLE conversation_summaries(conversation_id TEXT,title TEXT,step_count INTEGER,last_modified_time DATETIME,workspace_uris TEXT,status TEXT,not_fully_idle INTEGER,killed INTEGER,preview TEXT);
            INSERT INTO conversation_summaries VALUES('a','Task',8,\(fx.milliseconds),'["file:///tmp/Example"]','CASCADE_RUN_STATUS_RUNNING',1,0,'Do not read this field');
        """)
        var scanner = fx.scanner()
        let item = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(item.agent,"antigravity")
        XCTAssertEqual(item.phase,.working)
        XCTAssertEqual(item.cwd,"/tmp/Example")
        XCTAssertEqual(item.metadata["hostBundleID"],JumpHost.antigravity)
        XCTAssertEqual(item.metadata["stepCount"],"8")
        XCTAssertEqual(item.prompt,"")
        XCTAssertEqual(item.message,"")
        XCTAssertNotNil(MonitorTime.parse("2026-12-08 11:05:21.054860331+00:00"))
    }

    func testRexBlockAddressOnly() throws {
        let id = UUID().uuidString
        var event = IslandEvent(agent:"codex",sessionID:"rex",phase:.working,metadata:["rex_block":"block:"+id,"rex_session":"test-session"])
        XCTAssertEqual(TerminalNavigation.rexArguments(event),["block","focus","block:"+id,"--session","test-session"])
        event.metadata["rex_session"] = "--other"
        XCTAssertNil(TerminalNavigation.rexArguments(event))
        event.metadata["rex_block"] = ""
        XCTAssertNil(TerminalNavigation.rexArguments(event))
    }

    func testClaudeDesktopCanBeDisabledWithoutDisablingCLI() throws {
        let fx = try MonitorFixture()
        let id = "local_" + UUID().uuidString
        let file = try fx.path("Library/Application Support/Claude/claude-code-sessions/a/b/\(id).json")
        try JSONSerialization.data(withJSONObject:["sessionId":id,"title":"Desktop","status":"working"]).write(to:file)
        let transcript = try fx.path(".claude/projects/example/cli.jsonl")
        try fx.lines([["type":"user","sessionId":"cli","entrypoint":"cli","message":["content":"Test"]]]).write(to:transcript)
        var scanner = fx.scanner(options:.init(processDiscovery:false,includeClaudeDesktop:false))
        XCTAssertEqual(scanner.poll().map(\.sessionID),["cli"])
        XCTAssertFalse(scanner.observedRoots.contains { $0.path.contains("claude-code-sessions") })
        XCTAssertEqual(SessionMonitorOptions().lookback,7200)
    }

    func testClaudeChatUsesOnlyExactPublicRoutesAndStatus() throws {
        let id = UUID().uuidString.lowercased()
        XCTAssertEqual(ClaudeChatObservation.conversationID("https://claude.ai/chat/" + id),id)
        XCTAssertEqual(ClaudeChatObservation.conversationID("claude://claude.ai/chat/" + id + "?source=example"),id)
        XCTAssertNil(ClaudeChatObservation.conversationID("https://claude.ai.example.test/chat/" + id))
        XCTAssertNil(ClaudeChatObservation.conversationID("https://claude.ai/account/" + id))
        XCTAssertNil(ClaudeChatObservation.conversationID("https://example.test/?chat=" + id))
        let now = Date()
        let first = ClaudeChatObservation(id:id,title:"Fixture",running:true,ready:false,pid:222).update(nil,at:now)
        let done = ClaudeChatObservation(id:id,title:"Fixture",running:false,ready:true,pid:222).update(first,at:now.addingTimeInterval(3))
        XCTAssertEqual(first.phase,.working)
        XCTAssertEqual(done.phase,.completed)
        XCTAssertEqual(done.message,"")
        XCTAssertEqual(done.prompt,"")
        XCTAssertTrue(DesktopRequestMonitor.observesDesktopChat(done))
        XCTAssertNil(done.requestID)
        XCTAssertEqual(JumpHost.existingLink(for:done,bundle:JumpHost.claude)?.absoluteString,"claude://claude.ai/chat/" + id)
    }
}
