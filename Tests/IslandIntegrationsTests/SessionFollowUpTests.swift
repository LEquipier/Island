import Foundation
import IslandCore
import XCTest
@testable import IslandIntegrations

final class SessionFollowUpTests: XCTestCase {
    struct Demo {
        let home: TemporaryProfile
        let sender: SessionFollowUp
        var session: IslandEvent
        let file: URL
        let directory: URL

        init(_ agent: String = "codex", duration: TimeInterval = 8) throws {
            home = try TemporaryProfile()
            let base = home.home
            directory = base.appendingPathComponent("Example's Space")
            try IntegrationFiles.ownedDirectory(directory)
            let id = UUID().uuidString.lowercased()
            let binary = base.appendingPathComponent("local-" + agent)
            try IntegrationFiles.write(Data(fakeClient.utf8),to:binary,replacing:nil,mode:0o700)
            let rows: [HookJSON]
            if agent == "codex" {
                file = base.appendingPathComponent(".codex/sessions/2026/12/27/rollout-2026-12-27-\(id).jsonl")
                rows = [
                    ["type":"session_meta","payload":["id":id,"cwd":directory.path,"source":"cli","originator":"codex_cli_rs"]],
                    ["type":"event_msg","payload":["type":"task_complete","turn_id":"a"]]
                ]
            } else {
                file = base.appendingPathComponent(".claude/projects/example/\(id).jsonl")
                rows = [["type":"assistant","sessionId":id,"cwd":directory.path,"entrypoint":"cli",
                         "message":["stop_reason":"end_turn"]]]
                let trusted: HookJSON = ["projects":[directory.path:["hasTrustDialogAccepted":true]]]
                try IntegrationFiles.write(IntegrationFiles.json(trusted),to:base.appendingPathComponent(".claude.json"),replacing:nil)
            }
            let data = Data(rows.map { IntegrationFiles.text($0) + "\n" }.joined().utf8)
            try IntegrationFiles.write(data,to:file,replacing:nil)
            sender = SessionFollowUp(home:base,testing:[agent:binary],duration:duration)
            session = IslandEvent(agent:agent,sessionID:id,phase:.completed,cwd:directory.path,
                                  metadata:["source":"log","transcriptPath":file.path,"turnID":"a"])
        }
    }

    func testExplicitConfirmationAndSources() async throws {
        let fixture = try Demo()
        let sender = fixture.sender
        XCTAssertNil(sender.availability(for:fixture.session))
        do {
            _ = try await sender.send("Hello",to:fixture.session,confirmed:false,onEvent:{ _,_ in XCTFail() })
            XCTFail("No consent")
        } catch FollowUpError.confirmation {}
        for metadata in [["source":"ssh"],["remote":"lab"],["orca_session_id":"id"],["parentID":"parent"],
                         ["hostBundleID":"com.openai.codex"],["source":"custom"],["transcriptPath":"/tmp/other.sqlite"]] {
            var copy = fixture.session
            copy.metadata.merge(metadata) { _, new in new }
            XCTAssertNotNil(sender.availability(for:copy))
        }
        var copy = fixture.session
        copy.timestamp = .distantPast
        XCTAssertNotNil(sender.availability(for:copy))
        copy = fixture.session
        copy.phase = .approval
        XCTAssertNotNil(sender.availability(for:copy))
        copy = fixture.session
        copy.sessionID = "--help"
        XCTAssertNotNil(sender.availability(for:copy))
    }

    func testCodexPromptAndApprovalBridge() async throws {
        let fixture = try Demo()
        let approval = expectation(description:"command")
        let question = expectation(description:"choice")
        let result = try await fixture.sender.send("follow up",to:fixture.session,confirmed:true) { item, respond in
            if item.phase == .approval {
                XCTAssertEqual(item.command,"swift test")
                XCTAssertNotNil(item.requestID)
                approval.fulfill()
                respond?(IslandReply(.allow))
                respond?(IslandReply(.deny))
            } else if item.phase == .question {
                XCTAssertEqual(item.questions.first?.id,"tool")
                question.fulfill()
                respond?(IslandReply(.answer,answers:["tool":["Xcode"]]))
            }
        }
        XCTAssertEqual(result,"local completion")
        await fulfillment(of:[approval,question],timeout:1)
    }

    func testClaudeQuestionsAndNoWrites() async throws {
        let fixture = try Demo("claude")
        let question = expectation(description:"Claude selection")
        let result = try await fixture.sender.send("follow up",to:fixture.session,confirmed:true) { item,reply in
            XCTAssertNotEqual(item.phase,.approval)
            if item.phase == .question {
                question.fulfill()
                reply?(.init(.answer,answers:["q1":["Xcode"]]))
            }
        }
        XCTAssertEqual(result,"local Claude completion")
        await fulfillment(of:[question],timeout:1)
    }

    func testTextUsesStdinWithoutCommandInterpolation() async throws {
        let fixture = try Demo()
        let marker = fixture.directory.appendingPathComponent("unexpected")
        let message = "--pretend '\";\n$(touch unexpected)\n中文"
        let result = try await fixture.sender.send(message,to:fixture.session,confirmed:true,onEvent:{ _,_ in })
        XCTAssertEqual(result,message)
        XCTAssertFalse(FileManager.default.fileExists(atPath:marker.path))
    }

    func testStaleAndChangedFilesAreRejected() async throws {
        let fixture = try Demo()
        var session = fixture.session
        session.cwd = fixture.home.home.path
        do {
            _ = try await fixture.sender.send("do not send",to:session,confirmed:true,onEvent:{ _,_ in XCTFail() })
            XCTFail("Changed workspace")
        } catch FollowUpError.unverified {}
        session = fixture.session
        session.metadata["pid"] = String(getpid())
        do {
            _ = try await fixture.sender.send("do not send",to:session,confirmed:true,onEvent:{ _,_ in XCTFail() })
            XCTFail("Active process")
        } catch FollowUpError.busy {}
        let live = try Data(contentsOf:fixture.file) + Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n".utf8)
        try live.write(to:fixture.file)
        do {
            _ = try await fixture.sender.send("do not send",to:fixture.session,confirmed:true,onEvent:{ _,_ in XCTFail() })
            XCTFail("Active turn")
        } catch FollowUpError.busy {}
    }

    func testUntrustedWorkspaceIsRejected() async throws {
        let fixture = try Demo("claude")
        try FileManager.default.removeItem(at:fixture.home.home.appendingPathComponent(".claude.json"))
        do {
            _ = try await fixture.sender.send("do not send",to:fixture.session,confirmed:true,onEvent:{ _,_ in XCTFail() })
            XCTFail("Untrusted project")
        } catch FollowUpError.trust {}
    }

    func testTimeoutAndCancelCleanUpPendingEvents() async throws {
        let fixture = try Demo(duration:1.5)
        let cancelled = expectation(description:"timeout released approval")
        do {
            _ = try await fixture.sender.send("follow up",to:fixture.session,confirmed:true,onEvent:{ _,_ in },
                                              onCancel:{ _ in cancelled.fulfill() })
            XCTFail("Missing timeout")
        } catch FollowUpError.timedOut {}
        await fulfillment(of:[cancelled],timeout:1)
        XCTAssertNil(fixture.sender.availability(for:fixture.session))
        let busy = expectation(description:"interactive")
        let task = Task {
            try await fixture.sender.send("follow up",to:fixture.session,confirmed:true) { event,_ in
                if event.phase == .approval { busy.fulfill() }
            }
        }
        await fulfillment(of:[busy],timeout:1)
        XCTAssertNotNil(fixture.sender.availability(for:fixture.session))
        do {
            _ = try await fixture.sender.send("duplicate",to:fixture.session,confirmed:true,onEvent:{ _,_ in XCTFail() })
            XCTFail("Duplicate send")
        } catch FollowUpError.busy {}
        fixture.sender.cancel(fixture.session.key)
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch FollowUpError.cancelled {}
    }
}

/// A fake process with synthetic JSON fixtures. It never launches an agent,
/// accesses credentials, calls a provider or executes the text it receives.
private let fakeClient = #"""
#!/usr/bin/python3 -I
import json, os, sys
from pathlib import Path
def read():
    row = json.loads(sys.stdin.readline())
    assert "follow up" not in sys.argv
    return row
def emit(**values):
    print(json.dumps(values), flush=True)

if "app-server" in sys.argv:
    log = next(Path(os.environ["CODEX_HOME"]).glob("sessions/*/*/*/*.jsonl"))
    meta = json.loads(log.read_text().splitlines()[0])["payload"]
    sid = meta["id"]
    thread = dict(id=sid,cwd=meta["cwd"],source="cli",path=str(log),status={"type":"idle"})
    assert read()["method"] == "initialize"
    emit(id=1,result={})
    assert read()["method"] == "initialized"
    assert read()["method"] == "thread/read"
    emit(id=2,result=dict(thread=thread))
    resume = read()
    assert resume["method"] == "thread/resume"
    assert resume["params"]["threadId"] == sid
    assert resume["params"]["sandbox"] == "read-only"
    assert resume["params"]["approvalPolicy"] == "untrusted"
    emit(id=3,result=dict(thread=thread,approvalPolicy="untrusted",approvalsReviewer="user",cwd=meta["cwd"],
                           sandbox=dict(type="readOnly",networkAccess=False)))
    start = read()
    assert start["method"] == "turn/start"
    assert start["params"]["sandboxPolicy"] == {"type":"readOnly","networkAccess":False}
    message = start["params"]["input"][0]["text"]
    assert message not in sys.argv
    emit(id=4,result=dict(turn={"id":"turn-x"}))
    ctx = dict(threadId=sid, turnId="turn-x")
    if message.startswith("test-web-"):
        destination = "https://login.example.test/opaque-path?state=opaque-secret#private-fragment"
        request = dict(ctx, serverName="example_mcp", mode="url", url=destination,
                       message="Do not export: " + destination, elicitationId="private-elicitation")
        def ask(wire, params):
            emit(id=wire,method="mcpServer/elicitation/request",params=params)
        def check(wire, action):
            assert read() == {"id":wire,"result":{"action":action,"content":None}}
        if message == "test-web-invalid":
            for wire, patch in enumerate([
                dict(mode="form", requestedSchema={}), dict(mode="openai/form"),
                dict(threadId="not-the-thread"), dict(turnId="stale"), dict(turnId=5),
                dict(url="file:///invalid"), dict(url="https://user:password@example.test"),
                dict(elicitationId=""),dict(serverName=""),dict(message="")
            ],start=21):
                ask(wire,dict(request,**patch))
                check(wire,"decline")
        elif message == "test-web-two":
            ask(90,dict(request,turnId=None))
            ask("second",dict(request,elicitationId="other",url="https://other.example.test/sign-in"))
            replies = [read(),read()]
            assert {row["id"] for row in replies} == {90,"second"}
            assert all(row["result"] == {"action":"decline","content":None} for row in replies)
        elif message == "test-web-resolved":
            ask("r",request)
            emit(method="serverRequest/resolved",params={"threadId":sid,"requestId":"r"})
        else:
            if message == "test-web-accept":
                request.pop("turnId")
            ask("request-private",request)
            expected = {"test-web-accept":"accept", "test-web-skip":"cancel"}.get(message,"decline")
            check("request-private",expected)
            emit(method="serverRequest/resolved",params={"threadId":sid,"requestId":"request-private"})
        message = "web test complete"
    if message == "follow up":
        emit(id=10,method="item/permissions/requestApproval",params=dict(ctx,permissions={"network":{"enabled":True}}))
        assert read()["result"]["permissions"] == {}
        emit(id=11,method="item/commandExecution/requestApproval",params=dict(ctx,command="swift test",cwd=meta["cwd"]))
        assert read()["result"]["decision"] == "accept"
        emit(id=12,method="item/tool/requestUserInput",params=dict(ctx,questions=[
            {"id":"tool","question":"Which?","options":[{"label":"Xcode"},{"label":"Terminal"}]}
        ]))
        assert read()["result"]["answers"]["tool"]["answers"] == ["Xcode"]
        message = "local completion"
    emit(method="item/completed",params=dict(ctx,item=dict(type="agentMessage",text=message,phase="final_answer")))
    emit(method="turn/completed",params={"threadId":sid,"turn":{"id":"turn-x","status":"completed"}})
else:
    assert "plan" in sys.argv and "--strict-mcp-config" in sys.argv
    sid = sys.argv[sys.argv.index("--resume") + 1]
    init = read()
    emit(type="control_response",response={"request_id":init["request_id"],"subtype":"success"})
    user = read()
    assert user["session_id"] == sid and user["message"]["content"] == "follow up"
    emit(type="control_request",request_id="deny",request={"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"echo hello"}})
    assert read()["response"]["response"]["behavior"] == "deny"
    emit(type="control_request",request_id="answer",request={"subtype":"can_use_tool","tool_name":"AskUserQuestion",
         "input":{"questions":[{"question":"Which?","options":[{"label":"Xcode"},{"label":"Terminal"}]}]}})
    result = read()["response"]["response"]
    assert result["behavior"] == "allow" and result["updatedInput"]["answers"]["Which?"] == "Xcode"
    emit(type="result",session_id=sid,subtype="success",is_error=False,result="local Claude completion")
"""#
