import XCTest
import Foundation
import IslandCore
@testable import IslandMonitor

final class SessionMetricsTests: XCTestCase {
    func testCodexTurnSpeedDoesNotCountPreviousTurnsOrDuplicateUsageRecords() throws {
        let fx = try MonitorFixture()
        let t = fx.milliseconds
        let file = try fx.codexFile("test")
        let rows:[Object] = [
            ["timestamp":t-20_000,"type":"event_msg","payload":["type":"task_started","turn_id":"previous"]],
            ["timestamp":t-16_000,"type":"event_msg","payload":["type":"token_count","info":["total_token_usage":["output_tokens":400]]]],
            ["timestamp":t-5000,"type":"event_msg","payload":["type":"task_started","turn_id":"current","model_context_window":2000]],
            ["timestamp":t,"type":"token_usage_record","payload":["response_id":"model-1","turn_token_usage":["output_tokens":125],"thread_token_usage":["input_tokens":1200,"output_tokens":525],"usage":["total_tokens":1000,"output_tokens":125]]],
            ["timestamp":t,"type":"event_msg","payload":["type":"token_count","info":["total_token_usage":["input_tokens":1200,"output_tokens":525],"last_token_usage":["total_tokens":1000,"output_tokens":125]]]]
        ]
        try fx.lines(rows).write(to:file)
        var scanner = fx.scanner()
        let event = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(event.metadata["outputSpeed"],"25.0")
        XCTAssertEqual(event.metadata["outputSpeedSource"],"elapsed")
        XCTAssertEqual(event.metadata["turnOutputTokens"],"125")
        XCTAssertEqual(event.metadata["outputTokens"],"525")
        XCTAssertEqual(event.metadata["contextPercent"],"50")
    }

    func testClaudeCurrentUsageIncludesCacheWithoutDuplicatingMessageFragments() throws {
        let fx = try MonitorFixture()
        let rows:[Object] = [
            ["type":"user","message":["content":"Task"],"timestamp":fx.milliseconds-4000],
            ["type":"assistant","timestamp":fx.milliseconds-2500,"message":["id":"block-a","model":"sample","content":[["type":"text","text":"First"]],"usage":["input_tokens":40,"output_tokens":25]]],
            ["type":"assistant","timestamp":fx.milliseconds-2000,"message":["id":"block-a","model":"sample","content":[["type":"text","text":"Updated"]],"usage":["input_tokens":40,"output_tokens":50]]],
            ["type":"assistant","timestamp":fx.milliseconds,"message":["id":"block-b","model":"sample","content":[["type":"text","text":"Done"]],"stop_reason":"end_turn","usage":["input_tokens":150,"cache_creation_input_tokens":50,"cache_read_input_tokens":250,"output_tokens":50]]],
            ["type":"cost-state","modelUsage":["sample":["contextWindow":1000]]]
        ]
        try fx.lines(rows).write(to:fx.path(".claude/projects/Example/thread.jsonl"))
        var scanner = fx.scanner()
        let event = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(event.metadata["contextPercent"],"50")
        XCTAssertEqual(event.metadata["outputSpeed"],"25.0")
        XCTAssertEqual(event.metadata["turnOutputTokens"],"100")
    }

    func testExplicitRatesAndFakeElapsedTimes() {
        var meter = OutputMeter()
        var metadata: [String:String] = [:]
        let now = Date()
        meter.start(now)
        meter.consume(["output_tokens":80],time:now)
        meter.annotate(&metadata)
        XCTAssertNil(metadata["outputSpeed"])
        meter.consume(["output_tokens":80,"output_duration_ms":2000],time:now)
        meter.annotate(&metadata)
        XCTAssertEqual(metadata["outputSpeed"],"40.0")
        XCTAssertEqual(metadata["outputSpeedSource"],"reported")
        meter.start(now)
        meter.consume(["tokens_per_second":55.2],time:nil)
        meter.annotate(&metadata)
        XCTAssertEqual(metadata["outputSpeed"],"55.2")
    }

    func testGoalStorageStatusBudgetAndRemoval() throws {
        let fx = try MonitorFixture()
        let id = "thread"
        try fx.lines([["type":"session_meta","payload":["id":id,"cwd":"/tmp/Sample"]],
                      ["type":"event_msg","timestamp":fx.milliseconds-5000,"payload":["type":"user_message","message":"/goal First objective"]]]).write(to:fx.codexFile(id))
        let db = ".codex/goals_1.sqlite"
        try fx.database(db,sql:"""
           CREATE TABLE thread_goals(thread_id TEXT, objective TEXT, status TEXT, token_budget INTEGER,
             tokens_used INTEGER, time_used_seconds INTEGER, updated_at_ms INTEGER);
           INSERT INTO thread_goals VALUES('thread','Current objective','active',2000,750,12,\(fx.milliseconds));
           INSERT INTO thread_goals VALUES('no-transcript','No card','active',100,42,2,\(fx.milliseconds));
        """)
        var scanner = fx.scanner()
        let first = scanner.poll()
        XCTAssertEqual(first.count,1)
        let event = try XCTUnwrap(first.first)
        XCTAssertEqual(event.metadata["goal"],"Current objective")
        XCTAssertEqual(event.metadata["goalStatus"],"active")
        XCTAssertEqual(event.metadata["goalTokensUsed"],"750")
        XCTAssertEqual(event.metadata["goalTokenBudget"],"2000")
        XCTAssertEqual(event.metadata["goalBudgetPercent"],"38")
        XCTAssertEqual(event.metadata["goalElapsed"],"12")
        XCTAssertTrue(scanner.poll().isEmpty)
        try fx.database(db, sql: "UPDATE thread_goals SET tokens_used=1500, time_used_seconds=25 WHERE thread_id='thread'")
        let progress = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(progress.metadata["goalBudgetPercent"], "75")
        XCTAssertEqual(progress.metadata["goalElapsed"], "25")
        try fx.database(db,sql:"UPDATE thread_goals SET status='paused',updated_at_ms=\(fx.milliseconds+2) WHERE thread_id='thread';")
        XCTAssertEqual(scanner.poll(force:true).first?.metadata["goalStatus"],"paused")
        try fx.database(db,sql:"DELETE FROM thread_goals")
        let cleared = try XCTUnwrap(scanner.poll(force:true).first)
        XCTAssertEqual(cleared.metadata["goal"],"")
        XCTAssertEqual(cleared.metadata["goalStatus"],"cleared")
        XCTAssertTrue(scanner.poll().isEmpty)
        XCTAssertEqual(scanner.trackedEvents[event.key]?.metadata["goalStatus"],"cleared")
    }

    func testSlashGoalAndNativeGoalEvents() {
        var record = SessionRecord(agent:"claude",id:"unit")
        record.user("<command-name>/goal</command-name><command-args>Pass tests</command-args>",at:Date())
        XCTAssertEqual(record.goal.objective,"Pass tests")
        XCTAssertEqual(record.goal.status,"active")
        record.user("/goal pause",at:Date())
        XCTAssertEqual(record.goal.status,"paused")
        record.user("/goal resume",at:Date())
        XCTAssertEqual(record.goal.status,"active")
        record.consume(["type":"goal/completed"],defaultDate:Date())
        XCTAssertEqual(record.goal.status,"complete")
        record.user("/goal clear",at:Date())
        XCTAssertEqual(record.goal.status,"cleared")
        XCTAssertTrue(record.goal.objective.isEmpty)
        record.consume(["type":"goal/created","data":["objective":"Check build"]],defaultDate:Date())
        XCTAssertEqual(record.goal.objective,"Check build")
        XCTAssertEqual(record.goal.status,"active")
    }

    func testGoalLimitEventsPreserveObjectiveAndCounters() {
        var record = SessionRecord(agent: "codex", id: "unit")
        record.consume(["type": "goal_started", "objective": "Build", "token_budget": 100], defaultDate: Date())
        record.consume(["type": "event_msg", "payload": ["type": "goal_budget_limited", "tokens_used": 100]],
                       defaultDate: Date())
        XCTAssertEqual(record.goal.status, "budget_limited")
        XCTAssertEqual(record.goal.used, 100)
        record.consume(["type": "goal/usage_limited"], defaultDate: Date())
        XCTAssertEqual(record.goal.status, "usage_limited")
        XCTAssertEqual(record.goal.objective, "Build")
        XCTAssertEqual(record.goal.budget, 100)
    }

    func testCodexCompactionIsTransientAndDoesNotCompleteATurn() throws {
        let fixture = try MonitorFixture()
        let file = try fixture.codexFile(UUID().uuidString)
        try fixture.lines([
            ["type": "event_msg", "payload": ["type": "user_message", "message": "Example"]],
            ["type": "event_msg", "payload": ["type": "item_started", "item": ["type": "ContextCompaction"]]]
        ]).write(to: file)
        var scanner = fixture.scanner()
        let start = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(start.phase, .working)
        XCTAssertEqual(start.tool, "Compact")
        XCTAssertEqual(start.metadata["compact"], "start")
        try fixture.append(fixture.lines([["type": "compacted", "payload": ["message": "Internal summary"]]]), to: file)
        let end = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(end.phase, .working)
        XCTAssertEqual(end.metadata["compact"], "end")
        XCTAssertEqual(end.prompt, "Example")
        XCTAssertTrue(end.message.isEmpty)
        try fixture.append(fixture.lines([
            ["type": "response_item", "payload": ["type": "function_call", "name": "Read"]]
        ]), to: file)
        let resumed = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(resumed.tool, "Read")
        XCTAssertNil(resumed.metadata["compact"])
    }

    func testClaudeCompactionNeverSubstitutesItsSummaryForTheUserPrompt() {
        var record = SessionRecord(agent: "claude", id: "example")
        record.user("Original", at: Date())
        record.consume(["type": "system", "subtype": "status", "status": "compacting"], defaultDate: Date())
        XCTAssertEqual(record.event.metadata["compact"], "start")
        record.consume(["type": "system", "subtype": "compact_boundary"], defaultDate: Date())
        record.consume(["type": "user", "isCompactSummary": true, "message": ["content": "Summary"]], defaultDate: Date())
        XCTAssertEqual(record.event.prompt, "Original")
        XCTAssertEqual(record.event.metadata["compact"], "end")
        record.assistant("Ready", at: Date(), finished: true)
        record.consume(["type": "system", "subtype": "compact_boundary"], defaultDate: Date())
        XCTAssertEqual(record.event.phase, .completed)
        XCTAssertNil(record.event.metadata["compact"])
        XCTAssertTrue(record.event.tool.isEmpty)
    }

    func testRecordedServerNotificationsAreBoundToThreadAndTurn() {
        var record = SessionRecord(agent: "codex", id: "thread")
        record.newTurn("current", at: Date())
        func notify(_ method: String, _ fields: Object) {
            record.consume(["method": method, "params": fields], defaultDate: Date())
        }
        let item: Object = ["type": "contextCompaction"]
        notify("item/started", ["threadId": "other", "turnId": "current", "item": item])
        notify("item/started", ["threadId": "thread", "turnId": "old", "item": item])
        XCTAssertTrue(record.event.tool.isEmpty)
        notify("item/started", ["threadId": "thread", "turnId": "current", "item": item])
        XCTAssertEqual(record.event.metadata["compact"], "start")
        notify("item/completed", ["threadId": "thread", "turnId": "current", "item": item])
        XCTAssertEqual(record.event.metadata["compact"], "end")

        notify("thread/goal/updated", ["threadId": "thread", "goal": ["threadId": "other", "objective": "Foreign"]])
        XCTAssertEqual(record.goal.objective, "")
        let first: Object = ["threadId": "thread", "objective": "Build", "status": "active",
                             "tokensUsed": 42, "tokenBudget": 100]
        notify("thread/goal/updated", ["threadId": "thread", "goal": first])
        XCTAssertEqual(record.goal.used, 42)
        let updated: Object = ["threadId": "thread", "objective": "Build", "tokenBudget": NSNull()]
        notify("thread/goal/updated", ["threadId": "thread", "goal": updated])
        XCTAssertNil(record.goal.budget)
        XCTAssertEqual(record.goal.used, 42)
        notify("thread/goal/updated", ["threadId": "thread", "goal": ["threadId": "thread", "objective": "Ship"]])
        XCTAssertNil(record.goal.used)
        notify("thread/goal/cleared", ["threadId": "other"])
        XCTAssertEqual(record.goal.objective, "Ship")
        notify("thread/goal/cleared", ["threadId": "thread"])
        XCTAssertEqual(record.goal.status, "cleared")
        XCTAssertEqual(record.goal.objective, "")
    }

    func testRecoverableCodexErrorDoesNotDeclareFailureBeforeRetry() {
        var record = SessionRecord(agent: "codex", id: "thread")
        record.newTurn("current", at: Date())
        let error: Object = ["type": "error", "willRetry": true, "message": "Transient"]
        record.consume(["type": "event_msg", "payload": error], defaultDate: Date())
        XCTAssertEqual(record.event.phase, .working)
        XCTAssertTrue(record.event.message.isEmpty)
        let terminal: Object = ["type": "turn_failed", "error": ["message": "Failed"]]
        record.consume(["type": "event_msg", "payload": terminal], defaultDate: Date())
        XCTAssertEqual(record.event.phase, .failed)
        XCTAssertEqual(record.event.message, "Failed")
    }

    func testDSHProjectionAndThroughput() throws {
        let fx = try MonitorFixture()
        let file = try fx.path(".dsh/sessions/project/session-id/session.v4.jsonl")
        try fx.lines([
            ["type":"session","id":"session-id","cwd":"/tmp/Fixture"],
            ["type":"user/message","time":fx.milliseconds-2000,"data":["source":["kind":"user"],"content":"Task"]],
            ["type":"assistant/message","time":fx.milliseconds,"data":["message":["id":"msg","content":"Done"],"usage":["outputTokens":90]]]
        ]).write(to:file)
        let rows: Object = [
            "goal":["val":["current":["objective":"Verify","status":"active"]]],
            "contextPressure":["val":["pressureTokens":125,"contextWindow":500]],
            "tokenUsage":["val":["totals":["uncachedInputTokens":1100,"cacheReadTokens":600,"outputTokens":810]]],
            "title":["val":"Current session"],"modelSelection":["val":["lastUsed":["model":"example"]]],
            "todos":["val":[["title":"Review","status":"completed"]]]
        ]
        let value:Object = ["record":["identity":["cwd":"/tmp/Fixture"],"rows":rows]]
        try JSONSerialization.data(withJSONObject:value).write(to:fx.path(".dsh/storages/session_projcache/sessions/session-id.json"))
        var scanner = fx.scanner()
        let result = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(result.metadata["goal"],"Verify")
        XCTAssertEqual(result.metadata["contextPercent"],"25")
        XCTAssertEqual(result.metadata["inputTokens"],"1700")
        XCTAssertEqual(result.metadata["outputTokens"],"810")
        XCTAssertEqual(result.metadata["outputSpeed"],"45.0")
        XCTAssertEqual(result.title,"Current session")
        XCTAssertEqual(result.model,"example")
        try fx.lines([
            ["type":"session","id":"replacement","cwd":"/tmp/Fixture"],
            ["type":"user/message","time":fx.milliseconds,"data":["source":["kind":"user"],"content":"New"]]
        ]).write(to: file, options: .atomic)
        let replacement = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(replacement.sessionID, "replacement")
        XCTAssertNil(replacement.metadata["goal"])
        XCTAssertNotEqual(replacement.title, "Current session")
    }

    func testMiMoSharesOpenCodeFormatWithIndependentIdentity() throws {
        let fx = try MonitorFixture()
        try fx.database(".local/share/mimocode/mimocode.db",sql:"""
            CREATE TABLE session_v2(id TEXT, directory TEXT, title TEXT, time_updated INTEGER);
            CREATE TABLE session_message(session_id TEXT, seq INTEGER, type TEXT, data TEXT);
            INSERT INTO session_v2 VALUES('shared','/tmp/Unit','Mimo',\(fx.milliseconds));
            INSERT INTO session_message VALUES('shared',1,'user','{"text":"Task"}');
            INSERT INTO session_message VALUES('shared',2,'assistant','{"model":{"id":"test"},"content":[{"type":"text","text":"Ready"}],"time":{"created":\(fx.milliseconds-8000),"completed":\(fx.milliseconds)},"tokens":{"input":160,"output":400}}');
        """)
        var scanner = fx.scanner()
        let event = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(event.agent,"mimocode")
        XCTAssertEqual(event.metadata["outputSpeed"],"50.0")
        XCTAssertEqual(event.phase,.completed)
    }
}

extension SessionMetricsTests {
    func testCompletedLogSnapshotIncludesDurationOnlyForTheCurrentTurn() throws {
        let fx = try MonitorFixture()
        let t = fx.milliseconds
        let file = try fx.codexFile("duration")
        let rows: [Object] = [
            ["timestamp":t-300_000,"type":"event_msg","payload":["type":"task_started","turn_id":"old"]],
            ["timestamp":t-175_000,"type":"event_msg","payload":["type":"task_complete","last_agent_message":"Previous"]],
            ["timestamp":t-65_000,"type":"event_msg","payload":["type":"task_started","turn_id":"new"]],
            ["timestamp":t-62_000,"type":"event_msg","payload":["type":"user_message","message":"Test"]],
            ["timestamp":t,"type":"event_msg","payload":["type":"task_complete","last_agent_message":"Done"]]
        ]
        try fx.lines(rows).write(to:file)
        var scanner = fx.scanner()
        let event = try XCTUnwrap(scanner.poll().first)
        var board = SessionBoard()
        board.ingest(event)
        let raw = try XCTUnwrap(board.visible.first?.current.metadata["turnElapsed"])
        XCTAssertEqual(try XCTUnwrap(Double(raw)), 65, accuracy: 0.01)
    }
}
