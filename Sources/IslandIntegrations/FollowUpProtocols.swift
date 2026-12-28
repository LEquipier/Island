import Foundation
import IslandCore

extension FollowUpRun {
    func runCodex(_ host: FollowUpTransport, text: String, identity: FollowUpIdentity) throws {
        func call(_ id: Int, _ method: String, _ parameters: HookJSON) throws -> HookJSON {
            try check()
            try host.send(["id":id,"method":method,"params":parameters])
            let limit = min(deadline,ProcessInfo.processInfo.systemUptime + 30)
            while ProcessInfo.processInfo.systemUptime < limit {
                guard let packet = try pump(host) else { continue }
                if packet["id"] as? Int == id && packet["method"] == nil {
                    guard let result = packet["result"] as? HookJSON else { throw FollowUpError.rejected }
                    return result
                }
                if packet["id"] != nil && packet["method"] != nil {
                    try failUnknown(host,packet)
                }
            }
            throw FollowUpError.timedOut
        }
        func verify(_ snapshot: HookJSON) throws {
            let thread = snapshot.dict("thread")
            let log = thread.text("path")
            guard thread.text("id") == session.sessionID, identity.sameDirectory(thread.text("cwd")),
                  ["cli","exec"].contains(thread.text("source")), thread.text("parentThreadId").isEmpty,
                  !thread.boolean("ephemeral"), log.hasPrefix("/"),
                  URL(fileURLWithPath:log).resolvingSymlinksInPath().path == identity.transcript.resolvingSymlinksInPath().path
            else { throw FollowUpError.unverified }
            guard ["idle","notLoaded"].contains(thread.dict("status").text("type")) else { throw FollowUpError.busy }
        }

        _ = try call(1,"initialize",["clientInfo":["name":"island","title":"Island","version":"1.0"],
                                    "capabilities":["experimentalApi":true]])
        try host.send(["method":"initialized"])
        let id = session.sessionID
        try verify(call(2,"thread/read",["threadId":id,"includeTurns":false]))
        try identity.recheck()
        let resume = try call(3,"thread/resume",[
            "threadId":id,"excludeTurns":true,"cwd":identity.directory.path,"sandbox":"read-only",
            "approvalPolicy":"untrusted","approvalsReviewer":"user"
        ])
        try verify(resume)
        let policy = resume.dict("sandbox")
        guard resume.text("approvalPolicy") == "untrusted", resume.text("approvalsReviewer") == "user",
              identity.sameDirectory(resume.text("cwd")), policy.text("type") == "readOnly",
              !policy.boolean("networkAccess") else { throw FollowUpError.rejected }
        try check()
        let options: HookJSON = [
            "threadId":id, "input":[["type":"text","text":text]], "approvalPolicy":"untrusted",
            "approvalsReviewer":"user","sandboxPolicy":["type":"readOnly","networkAccess":false] as HookJSON
        ]
        try host.send(["id":4,"method":"turn/start","params":options])
        started(text)
        var edits = [String:[HookJSON]]()
        var lastText = ""
        while true {
            guard let packet = try pump(host) else { continue }
            if packet["id"] as? Int == 4 && packet["method"] == nil {
                let result = packet.dict("result").dict("turn")
                guard let next = result.text("id").nonempty, turnID.isEmpty || next == turnID else { throw FollowUpError.rejected }
                turnID = next
                continue
            }
            let params = packet.dict("params")
            let method = packet.text("method")
            if packet["id"] != nil {
                // Codex permits an absent/null turnId for MCP elicitation. It
                // still has to belong to this stream's single active turn.
                let web = method == "mcpServer/elicitation/request"
                let sameTurn = params.text("turnId") == turnID ||
                    (web && (params["turnId"] == nil || params["turnId"] is NSNull))
                if !method.isEmpty, !turnID.isEmpty, params.text("threadId") == id, sameTurn {
                    try codexRequest(host,packet:packet,params:params,edits:edits,identity:identity)
                } else if web, let wire = packet["id"] {
                    try host.send(["id": wire, "result": ["action": "decline", "content": NSNull()] as HookJSON])
                } else { try failUnknown(host,packet) }
                continue
            }
            guard params.text("threadId") == id else { continue }
            let turn = params.dict("turn")
            if method == "turn/started" {
                let next = turn.text("id")
                guard !next.isEmpty, turnID.isEmpty || next == turnID else { throw FollowUpError.busy }
                turnID = next
                continue
            }
            if method == "serverRequest/resolved", let id = params["requestId"] {
                resolved(try requestID(id)); continue
            }
            guard !turnID.isEmpty, params.text("turnId") == turnID || turn.text("id") == turnID else { continue }
            let item = params.dict("item")
            switch method {
            case "item/started":
                let name = item.text("type")
                if name == "fileChange", edits.count < 32, let changes = item["changes"] as? [HookJSON] {
                    edits[item.text("id")] = changes
                }
                if ["fileChange","commandExecution","mcpToolCall","webSearch"].contains(name) {
                    onEvent(event(.working,tool:name),nil)
                }
            case "item/completed":
                if item.text("type") == "agentMessage" {
                    lastText = item.text("text")
                    if item.text("phase") == "final_answer" { finalText = lastText }
                }
                edits.removeValue(forKey:item.text("id"))
            case "turn/completed":
                guard turn.text("status") == "completed" else { throw FollowUpError.failed }
                if finalText.isEmpty { finalText = lastText }
                return
            default: continue
            }
        }
    }

    private func requestID(_ raw: Any) throws -> String {
        if let string = raw as? String, !string.isEmpty, string.utf8.count <= 512 { return "s:" + string }
        if let number = raw as? Int { return "i:" + String(number) }
        throw FollowUpError.protocolError
    }

    private func failUnknown(_ host: FollowUpTransport, _ packet: HookJSON) throws {
        guard let id = packet["id"] else { throw FollowUpError.protocolError }
        try host.send(["id":id,"error":["code":-32601,"message":"Unsupported request"] as HookJSON])
    }

    private func codexRequest(_ host: FollowUpTransport, packet: HookJSON, params: HookJSON, edits: [String:[HookJSON]],
                              identity: FollowUpIdentity) throws {
        guard let wire = packet["id"] else { throw FollowUpError.protocolError }
        let key = try requestID(wire)
        func response(_ result: HookJSON) -> HookJSON { ["id":wire,"result":result] }
        let method = packet.text("method")
        switch method {
        case "item/commandExecution/requestApproval","item/fileChange/requestApproval":
            let denied = response(["decision":"decline"])
            let work = params.text("cwd")
            guard params.text("environmentId").isEmpty, params.text("grantRoot").isEmpty,
                  work.isEmpty || identity.sameDirectory(work),
                  params["additionalPermissions"] == nil || params["additionalPermissions"] is NSNull,
                  params["networkApprovalContext"] == nil || params["networkApprovalContext"] is NSNull
            else { try host.send(denied); return }
            let command: String
            var item = event(.approval,message:params.text("reason"))
            if method == "item/commandExecution/requestApproval" {
                item.tool = "Bash"
                command = params.text("command")
            } else {
                guard let changes = edits[params.text("itemId")], !changes.isEmpty,
                      changes.allSatisfy({ !$0.text("path").isEmpty && $0["diff"] is String }) else {
                    try host.send(denied)
                    return
                }
                item.tool = "apply_patch"
                command = changes.map { change in
                    let kind = change.dict("kind").text("type")
                    return "*** " + kind + " " + change.text("path") + "\n" + change.text("diff")
                }.joined(separator:"\n")
                guard command.lazy.filter({ $0.isNewline }).prefix(2500).count < 2500 else {
                    try host.send(denied)
                    return
                }
                item.metadata["diff"] = command
            }
            let value = HookText.redact(HookText.clean(command,max:65536,multiline:true))
            guard !value.isEmpty, value == command.trimmingCharacters(in:.whitespacesAndNewlines) else {
                try host.send(denied)
                return
            }
            item.command = value
            try present(item,id:key) { answer in
                response(["decision":answer.action == .allow ? "accept" : "decline"])
            }
        case "item/tool/requestUserInput":
            let definitions = params["questions"] as? [HookJSON] ?? []
            var questions = HookPayload.questions(input:params,fallback:[:],enabled:true)
            guard !questions.isEmpty, questions.count == definitions.count, !definitions.contains(where: { $0.boolean("isSecret") }) else {
                try host.send(response(["answers":HookJSON()]))
                return
            }
            for index in definitions.indices {
                questions[index].allowText = definitions[index].boolean("isOther") || questions[index].options.isEmpty
            }
            var item = event(.question,tool:"request_user_input")
            item.questions = questions
            try present(item,id:key) { [weak self] answer in
                var values = HookJSON()
                if self?.valid(answer,questions:questions) == true {
                    for question in questions {
                        values[question.id] = ["answers":answer.answers[question.id] ?? []]
                    }
                }
                return response(["answers":values])
            }
        case "item/permissions/requestApproval":
            // No broad grants, no session-level rule changes.
            try host.send(response(["permissions":HookJSON(),"scope":"turn"]))
        case "mcpServer/elicitation/request":
            guard let destination = FollowUpWebDestination(params) else {
                try host.send(response(["action":"decline","content":NSNull()]))
                return
            }
            // Never copy server-provided text, identifiers or URLs to a
            // session event. The local panel queries the live request.
            let item = event(.approval,tool:"MCP")
            try present(item,id:key,web:destination) { answer in
                let action = answer.action == .allow ? "accept" : answer.action == .passthrough ? "cancel" : "decline"
                return response(["action":action,"content":NSNull()])
            }
        default: try failUnknown(host,packet)
        }
    }

    func runClaude(_ host: FollowUpTransport, text: String, identity: FollowUpIdentity) throws {
        let initID = UUID().uuidString
        try host.send(["type":"control_request","request_id":initID,
                       "request":["subtype":"initialize","hooks":NSNull(),"agents":NSNull()] as HookJSON])
        let startBy = min(deadline,ProcessInfo.processInfo.systemUptime + 30)
        var acknowledged = false
        while ProcessInfo.processInfo.systemUptime < startBy {
            guard let frame = try pump(host) else { continue }
            let answer = frame.dict("response")
            if frame.text("type") == "control_response", answer.text("request_id") == initID {
                guard answer.text("subtype") == "success" else { throw FollowUpError.rejected }
                acknowledged = true
                break
            }
            if frame.text("type") == "control_request" { try rejectClaude(host,frame) }
            if frame.text("type") == "result" { throw FollowUpError.rejected }
        }
        guard acknowledged else { throw FollowUpError.timedOut }
        try check()
        try identity.recheck()
        let id = session.sessionID
        try host.send(["type":"user","session_id":id,"message":["role":"user","content":text],"parent_tool_use_id":NSNull()])
        started(text)
        while true {
            guard let frame = try pump(host) else { continue }
            if let currentID = frame.text("session_id").nonempty, currentID != id { throw FollowUpError.unverified }
            switch frame.text("type") {
            case "system" where frame.text("subtype") == "init":
                if let permission = frame.text("permissionMode","permission_mode").nonempty, permission != "plan" {
                    throw FollowUpError.rejected
                }
            case "control_request": try claudeRequest(host,frame:frame,identity:identity)
            case "control_cancel_request": resolved(frame.text("request_id"))
            case "assistant":
                let pieces = frame.dict("message")["content"] as? [HookJSON] ?? []
                let body = pieces.filter { $0.text("type") == "text" }.map { $0.text("text") }.joined(separator:"\n")
                if !body.isEmpty { finalText = body }
            case "result":
                guard frame.text("session_id") == id, frame.text("subtype") == "success", !frame.boolean("is_error")
                else { throw FollowUpError.failed }
                if let response = frame.text("result").nonempty { finalText = response }
                return
            default: continue
            }
        }
    }

    private func rejectClaude(_ host: FollowUpTransport, _ frame: HookJSON) throws {
        try host.send(["type":"control_response","response":["subtype":"error","request_id":frame.text("request_id"),
                                                              "error":"Unsupported request"]])
    }

    private func claudeRequest(_ host: FollowUpTransport, frame: HookJSON, identity: FollowUpIdentity) throws {
        let request = frame.dict("request")
        let id = frame.text("request_id")
        guard request.text("subtype") == "can_use_tool", !id.isEmpty, id.utf8.count <= 512 else {
            try rejectClaude(host,frame)
            return
        }
        let tool = request.text("tool_name")
        let input = request.dict("input")
        let deny: HookJSON = ["behavior":"deny","message":"Not approved for this follow-up."]
        func output(_ value: HookJSON) -> HookJSON {
            ["type":"control_response","response":["subtype":"success","request_id":id,"response":value] as HookJSON]
        }
        guard ["Read","Glob","Grep","AskUserQuestion"].contains(tool), request.text("agent_id").isEmpty else {
            try host.send(output(deny))
            return
        }
        let payload: HookJSON = ["hook_event_name":"PermissionRequest","session_id":session.sessionID,"cwd":identity.directory.path,
                                 "tool_name":tool,"tool_input":input]
        let parsed = try HookPayload.parse(IntegrationFiles.json(payload),source:"claude",root:identity.paths.root)
        guard parsed.interactive, var item = parsed.events.first else { try host.send(output(deny)); return }
        item.message = HookText.redact(HookText.clean(request.text("description","decision_reason"),max:1024,multiline:true))
        try present(item,id:id) { [weak self] answer in
            if item.phase == .approval && answer.action == .allow {
                return output(["behavior":"allow","updatedInput":input])
            }
            if item.phase == .question && self?.valid(answer,questions:item.questions) == true {
                var original = input
                var answers = [String:String]()
                for q in item.questions { answers[q.question] = answer.answers[q.id]?.joined(separator:", ") }
                original["answers"] = answers
                return output(["behavior":"allow","updatedInput":original])
            }
            return output(deny)
        }
    }
}
