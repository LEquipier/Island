import Foundation
import IslandCore
import XCTest
@testable import IslandIntegrations

final class HookPayloadTests: XCTestCase {
    private func parse(_ fields: HookJSON, source: String = "claude") throws -> HookPayload {
        let profile = try TemporaryProfile()
        return try HookPayload.parse(IntegrationFiles.json(fields.merging(["session_id":"s1"]) { a, _ in a }), source: source, root: profile.root)
    }

    private func decode(_ answer: String) throws -> HookJSON {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(answer.utf8)) as? HookJSON)
    }

    func testPermissionsFollowNativeFormats() throws {
        for agent in ["codex","claude","copilot"] {
            let request = try parse(["hook_event_name":"PermissionRequest","tool_name":"Bash",
                                     "tool_input":["command":"swift test", "description":"Unit tests"]], source:agent)
            XCTAssertTrue(request.interactive, agent)
            XCTAssertEqual(request.events.first?.message, "Unit tests")
            XCTAssertEqual(request.output(for:.init(.passthrough)), "{}")
            XCTAssertEqual(request.output(for:.init(.answer)), "{}")
            XCTAssertEqual(request.output(for:.init(.allowSession)), "{}")
            for (action, reply) in [(IslandReply.Action.allow, "allow"),(.deny, "deny")] {
                let json = try decode(request.output(for:.init(action,text:"No")))
                let decision = agent == "copilot" ? json : json.dict("hookSpecificOutput").dict("decision")
                XCTAssertEqual(decision.text("behavior"),reply)
                XCTAssertEqual(decision.text("message"),action == .allow ? "" : "No")
                XCTAssertNil(decision["updatedInput"])
                XCTAssertNil(decision["updatedPermissions"])
                XCTAssertNil(decision["interrupt"])
            }
        }
    }

    func testPermissionRulesAreScopedToExactCommand() throws {
        let rule: HookJSON = ["type":"addRules","behavior":"allow","destination":"userSettings","rules":[["toolName":"Bash","ruleContent":"swift test"]]]
        let args: HookJSON = ["hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":["command":"swift test"],"permission_suggestions":[rule]]
        let payload = try parse(args)
        XCTAssertEqual(payload.events[0].metadata["allowSession"],"true")
        let result = try decode(payload.output(for:.init(.allowSession))).dict("hookSpecificOutput").dict("decision")
        XCTAssertEqual((result["updatedPermissions"] as? [HookJSON])?.first?.text("destination"),"session")
        for invalid in [["type":"setMode","mode":"acceptEdits"],["type":"addDirectories","destination":"userSettings"]] {
            var changed = args
            changed["permission_suggestions"] = [invalid]
            XCTAssertEqual(try parse(changed).output(for:.init(.allowSession)), "{}")
        }
    }

    func testClaudeQuestionsMustBeCompleteAndUseOriginalText() throws {
        let fields: HookJSON = ["tool_name":"AskUserQuestion","tool_input":["questions":[
            ["header":"Log","question":"Pick format","options":[["label":"JSON","description":"Structured"],["label":"Text"]]],
            ["question":"Which formats?","options":[["label":"JPG"],["label":"PNG"]],"multiSelect":true]
        ]] as HookJSON]
        for event in ["PreToolUse","PermissionRequest"] {
            var values = fields
            values["hook_event_name"] = event
            let payload = try parse(values)
            XCTAssertTrue(payload.interactive)
            XCTAssertEqual(payload.events[0].phase,.question)
            XCTAssertEqual(payload.events[0].questions.count,2)
            XCTAssertEqual(payload.events[0].questions.first?.options.first?.description,"Structured")
            XCTAssertEqual(payload.output(for: .init(.allow)),"{}")
            XCTAssertEqual(payload.output(for: .init(.answer, answers:["q1":["JSON"]])),"{}")
            let result = try decode(payload.output(for: .init(.answer, answers:["q1":["Other"], "q2":["JPG","PNG"]]))).dict("hookSpecificOutput")
            let updated = event == "PreToolUse" ? result.dict("updatedInput") : result.dict("decision").dict("updatedInput")
            XCTAssertEqual(updated["answers"] as? [String:String],["Pick format":"Other","Which formats?":"JPG, PNG"])
            XCTAssertEqual((updated["questions"] as? [HookJSON])?.count,2)
        }
    }

    func testClaudePlanWithFeedback() throws {
        let markdown = "# Refactor\n\n1. Update tests\n2. Run tests"
        let payload = try parse(["hook_event_name":"PreToolUse","tool_name":"ExitPlanMode","tool_input":["plan":markdown, "planFilePath":"/tmp/plan.md"]])
        XCTAssertTrue(payload.interactive)
        XCTAssertEqual(payload.events[0].metadata["plan"],markdown)
        let allow = try decode(payload.output(for:.init(.allow))).dict("hookSpecificOutput")
        XCTAssertEqual(allow.text("permissionDecision"), "allow")
        XCTAssertEqual(allow.dict("updatedInput").text("planFilePath"), "/tmp/plan.md")
        let revise = try decode(payload.output(for:.init(.feedback,text:"First add integration tests."))).dict("hookSpecificOutput")
        XCTAssertEqual(revise.text("permissionDecision"),"deny")
        XCTAssertEqual(revise.text("permissionDecisionReason"),"First add integration tests.")
    }

    func testElicitationFormsAndNonInteractiveFallback() throws {
        var form: HookJSON = ["hook_event_name":"Elicitation","message":"Select", "requested_schema":["type":"object","properties":["active":["type":"boolean"],"color":["type":"string","enum":["blue","red"]]] as HookJSON] as HookJSON]
        let payload = try parse(form)
        XCTAssertTrue(payload.interactive)
        let reply = try decode(payload.output(for:.init(.answer,answers:["active":["true"],"color":["blue"]]))).dict("hookSpecificOutput")
        XCTAssertEqual(reply.text("action"),"accept")
        XCTAssertEqual(reply.dict("content").text("color"),"blue")
        XCTAssertTrue(reply.dict("content").boolean("active"))
        form.removeValue(forKey:"requested_schema")
        XCTAssertFalse(try parse(form).interactive)
    }

    func testNonInteractiveDataCannotGrantPermission() throws {
        let dangerous: [HookJSON] = [
            ["hook_event_name":"Notification","notification_type":"permission_prompt","tool_name":"Bash","tool_input":["command":"swift test"]],
            ["hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":["command":"swift test"]],
            ["hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":["command":"AUTH_TOKEN=sensitive-value swift test"]],
            ["hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":["command":"first\u{202e}second"]],
            ["hook_event_name":"PermissionRequest","tool_name":"Bash"],
            ["hook_event_name":"PreToolUse","tool_name":"ExitPlanMode","tool_input":["planFilePath":"/nonexistent"]],
            ["hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","tool_input":["questions":[]]]
        ]
        for data in dangerous {
            let request = try parse(data)
            XCTAssertFalse(request.interactive)
            XCTAssertEqual(request.output(for:.init(.allow)),"{}")
            XCTAssertFalse(request.events[0].command.contains("sensitive-value"))
        }
    }

    func testUntrustedDetailsNeverReplaceTheCommand() throws {
        let payload = try parse(["hook_event_name":"PermissionRequest","tool_name":"Bash",
                                 "tool_input":["command":"swift test","diff":"a different operation"]])
        XCTAssertTrue(payload.events[0].command.contains("swift test"))
        XCTAssertNil(payload.events[0].metadata["diff"])
        let req = try parse(["hook_event_name":"PermissionRequest","tool_name":"Bash",
                             "tool_input":["description":"label only"]])
        XCTAssertFalse(req.interactive)
        let hidden = try parse(["hook_event_name":"PreToolUse","tool_name":"AskUserQuestion",
                                "tool_input":["questions":[["question":"Secret?","isSecret":true] as HookJSON]]])
        XCTAssertFalse(hidden.interactive)
        let longPlan = try parse(["hook_event_name":"PreToolUse","tool_name":"ExitPlanMode",
                                  "tool_input":["plan":String(repeating:"a\n",count:1700)]])
        XCTAssertFalse(longPlan.interactive)
    }

    func testEmbeddedFollowUpDoesNotCreateASecondPrompt() throws {
        let profile = try TemporaryProfile()
        let data = Data(#"{"hook_event_name":"PermissionRequest","session_id":"abc","tool_name":"Bash","tool_input":{"command":"swift test"}}"#.utf8)
        let output = IslandCommand.run(arguments:["--source","codex"],stdin:data,home:profile.home,
                                       environment:["ISLAND_FOLLOWUP":"codex:abc"])
        XCTAssertEqual(output.output,"{}\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath:profile.root.path))
    }

    func testNativeEventShapes() throws {
        let examples: [(String, String, IslandPhase)] = [
            ("gemini","BeforeAgent",.working), ("gemini","AfterAgent",.completed), ("cursor","beforeShellExecution",.working),
            ("cursor","beforeSubmitPrompt",.working), ("cursor","stop",.completed), ("copilot","userPromptSubmitted",.working),
            ("codex","SessionEnd",.ended), ("codex","Interrupt",.waiting), ("claude","SessionStart",.idle),
            ("claude","StopFailure",.failed), ("hermes","user-prompt-submit",.working), ("devin","session_end",.ended),
            ("dsh","PostToolUseFailure",.working), ("grok","PermissionResult",.working)
        ]
        for (source, event, phase) in examples {
            let payload = try parse(["hookEventName":event], source:source)
            XCTAssertEqual(payload.events.first?.phase,phase,source + " · " + event)
            XCTAssertTrue(payload.warnings.isEmpty)
        }
    }

    func testToolChangesAndTasks() throws {
        let edit = try parse(["hook_event_name":"PermissionRequest","tool_name":"Edit","tool_input":["file_path":"a.txt", "old_string":"before","new_string":"after"]])
        XCTAssertTrue(edit.events[0].metadata["diff"]?.contains("-before\n+after") == true)
        XCTAssertEqual(edit.events[0].metadata["files"],#"["a.txt"]"#)
        let todo = try parse(["hook_event_name":"PostToolUse","tool_name":"TodoWrite","tool_input":["todos":[["content":"Write unit tests", "status":"in_progress"]]]])
        XCTAssertTrue(todo.events[0].metadata["tasks"]?.contains("Write unit tests") == true)
    }

    func testManifestAndTypedTerminatingTool() throws {
        let profile = try TemporaryProfile()
        let path = profile.root.appendingPathComponent("integrations/bot-x.json")
        let manifest: HookJSON = [
            "displayName":"Release Bot", "stdoutResponse":"",
            "eventMap":["saved":"PostToolUse","begin":"SessionStart"],
            "fieldMap":["kind":"hook_event_name","channel":"session_id","where":"cwd"],
            "terminatingTools":[["name":"Publish","when":["final":true]] as HookJSON]
        ]
        try IntegrationFiles.write(IntegrationFiles.json(manifest),to:path,replacing:nil)
        var fields: HookJSON = ["kind":"saved","channel":"abc","where":"/tmp","cwd":"/wrong","tool_name":"Publish","tool_input":["final":true]]
        let payload = try HookPayload.parse(IntegrationFiles.json(fields),source:"bot-x",root:profile.root)
        XCTAssertEqual(payload.events.map(\.phase),[.working,.completed])
        XCTAssertEqual(payload.events[0].agentName,"Release Bot")
        XCTAssertEqual(payload.events[0].sessionID,"abc")
        XCTAssertEqual(payload.events[0].cwd,"/tmp")
        XCTAssertEqual(payload.output(for:.init(.allow)),"")
        fields["tool_input"] = ["final":1]
        XCTAssertEqual(try HookPayload.parse(IntegrationFiles.json(fields),source:"bot-x",root:profile.root).events.count,1)
        fields["kind"] = "PermissionRequest"
        XCTAssertFalse(try HookPayload.parse(IntegrationFiles.json(fields),source:"bot-x",root:profile.root).interactive)
    }

    func testCustomScriptsAndValidation() throws {
        let metadata: HookJSON = ["version":1, "project":"UI", "title":"  \u{202e}Sanitized  ", "model":"model", "effort":"high","jump":["thread_id":"r-1"]]
        let payload = try parse(["hookEventName":"USER_PROMPT_SUBMIT","prompt":"build","island":metadata],source:"acme")
        XCTAssertEqual(payload.events[0].title,"Sanitized")
        XCTAssertEqual(payload.events[0].model,"model")
        XCTAssertEqual(payload.events[0].metadata["ext.thread_id"],"r-1")
        XCTAssertEqual(payload.events[0].metadata["project"],"UI")
        XCTAssertEqual(payload.events[0].metadata["effort"],"high")
        for invalid in [["version": true] as HookJSON, ["version":2], ["jump":["_reserved":"r-1"]],["jump":["thread":""]]] {
            let bad = try parse(["hook_event_name":"Stop","island":invalid])
            XCTAssertFalse(bad.validationErrors.isEmpty)
        }
        for source in ["../x","_bad","5bad","foo bar","UPPER","name_custom_0","x\n",String(repeating:"x",count:65)] {
            XCTAssertThrowsError(try parse(["hook_event_name":"Stop"],source:source))
        }
    }

    func testCommandDoesNotLeakPayloadAndCanValidateOffline() throws {
        let profile = try TemporaryProfile()
        let args = ["--source","claude"]
        let payload = Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"s","prompt":"example-user-text"}"#.utf8)
        let validation = IslandCommand.run(arguments: args + ["--validate"],stdin:payload,home:profile.home,environment:[:])
        XCTAssertEqual(validation.status,0)
        XCTAssertEqual(try decode(validation.output)["ok"] as? Bool,true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.root.path))
        let offline = IslandCommand.run(arguments: args,stdin:payload,home:profile.home,environment:[:])
        XCTAssertEqual(offline.status,0)
        XCTAssertEqual(offline.output,"{}\n")
        let log = try String(contentsOf:profile.root.appendingPathComponent("logs/bridge.log"))
        XCTAssertFalse(log.contains("example-user-text"))
        XCTAssertTrue(log.contains("connect failed"))
        XCTAssertEqual(IslandCommand.run(arguments:["--validate"],stdin:payload,home:profile.home).status,1)
    }

    func testCommandEndToEndAndObservationOnly() throws {
        let profile = try TemporaryProfile()
        let bridge = IslandBridge(home:profile.home)
        defer { bridge.stop() }
        try bridge.start { event, reply in
            XCTAssertEqual(event.command,"swift test")
            if event.metadata["jumpOnly"] == "true" { XCTAssertNil(reply) }
            else { reply?(.init(.allow)) }
        }
        let input = Data(#"{"session_id":"x","tool_name":"Bash","tool_input":{"command":"swift test"}}"#.utf8)
        let args = ["--source","codex","--event","PermissionRequest","--timeout","2"]
        let approved = IslandCommand.run(arguments:args,stdin:input,home:profile.home,environment:[:])
        XCTAssertTrue(approved.output.contains(#""behavior":"allow""#))
        let observed = IslandCommand.run(arguments:args+["--observe-only"],stdin:input,home:profile.home,environment:[:])
        XCTAssertEqual(observed.output,"{}\n")
    }
}
