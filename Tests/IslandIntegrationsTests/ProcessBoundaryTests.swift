import Foundation
import IslandCore
import XCTest
@testable import IslandIntegrations

final class ProcessBoundaryTests: XCTestCase {
    private func command() throws -> URL {
        let product = Bundle(for:ProcessBoundaryTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("IslandBridgeCLI")
        guard FileManager.default.isExecutableFile(atPath:product.path) else { throw XCTSkip("Build IslandBridgeCLI beside the tests to exercise child processes.") }
        return product
    }

    private func launch(_ command: URL, _ args: [String], _ input: String, profile: TemporaryProfile) throws -> String {
        let app = Process(), pipe = Pipe(), output = Pipe(), errors = Pipe()
        app.executableURL = command
        app.arguments = args
        app.environment = ["HOME":profile.home.path,"ISLAND_HOME":profile.root.path,"PATH":"/usr/bin:/bin:/opt/homebrew/bin",
                           "TMPDIR":profile.home.path,"XDG_CONFIG_HOME":profile.home.path,"LANG":"en_US.UTF-8"]
        app.currentDirectoryURL = profile.home
        app.standardInput = pipe
        app.standardOutput = output
        app.standardError = errors
        let done = DispatchSemaphore(value:0)
        app.terminationHandler = { _ in done.signal() }
        try app.run()
        try pipe.fileHandleForWriting.write(contentsOf:Data(input.utf8))
        try pipe.fileHandleForWriting.close()
        guard done.wait(timeout:.now() + 15) == .success else {
            if app.isRunning { app.terminate() }
            throw IntegrationError.timedOut
        }
        let log = String(decoding:try errors.fileHandleForReading.readToEnd() ?? Data(),as:UTF8.self)
        XCTAssertEqual(app.terminationStatus,0,log)
        return String(decoding:try output.fileHandleForReading.readToEnd() ?? Data(),as:UTF8.self)
    }

    func testRealHookCommandsAndCrossProcessResponses() throws {
        let temp = try TemporaryProfile()
        let manager = HookManager(home:temp.home,helperURL:try command())
        try manager.install("codex")
        let bridge = IslandBridge(home:temp.home)
        defer { bridge.stop() }
        let arrival = expectation(description:"native CLI approval")
        try bridge.start { event, respond in
            XCTAssertEqual(event.agent,"codex")
            XCTAssertEqual(event.command,"swift test")
            arrival.fulfill()
            respond?(IslandReply(.deny,text:"Use the targeted test."))
        }
        let config = temp.home.appendingPathComponent(".codex/hooks.json")
        let hooks = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:config)) as? HookJSON)
        let commands = try XCTUnwrap(hooks.dict("hooks")["PermissionRequest"] as? [HookJSON])
        let handlers = try XCTUnwrap(commands.first?["hooks"] as? [HookJSON])
        let installed = try XCTUnwrap(handlers.first?.text("command"))
        let stdin = #"{"hook_event_name":"PermissionRequest","session_id":"test","tool_name":"Bash","tool_input":{"command":"swift test"}}"#
        let answer = try launch(URL(fileURLWithPath:"/bin/sh"),["-c",installed],stdin,profile:temp)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(answer.utf8)) as? HookJSON)
        let response = json.dict("hookSpecificOutput").dict("decision")
        XCTAssertEqual(response.text("behavior"),"deny")
        XCTAssertEqual(response.text("message"),"Use the targeted test.")
        wait(for:[arrival],timeout:1)
        bridge.stop()
        let fallback = try launch(manager.helperURL,["--source","codex"],stdin,profile:temp)
        XCTAssertEqual(fallback,"{}\n")
    }

    func testOpenCodeV1AndV2InMemoryHosts() throws {
        let temp = try TemporaryProfile()
        let node = ["/opt/homebrew/bin/node","/usr/local/bin/node","/usr/bin/node"].first { FileManager.default.isExecutableFile(atPath:$0) }
        guard let node else { throw XCTSkip("Node unavailable") }
        let manager = HookManager(home:temp.home,helperURL:try command())
        try manager.install("opencode")
        let bridge = IslandBridge(home:temp.home)
        defer { bridge.stop() }
        let approvals = expectation(description:"v1 and v2 approvals")
        approvals.expectedFulfillmentCount = 2
        let questions = expectation(description:"v1 and v2 questions")
        questions.expectedFulfillmentCount = 2
        try bridge.start { event, reply in
            if event.phase == .approval {
                XCTAssertNotNil(reply)
                approvals.fulfill()
                reply?(.init(.allow))
            }
            if event.phase == .question {
                XCTAssertNotNil(reply)
                questions.fulfill()
                if let first = event.questions.first { reply?(.init(.answer,answers:[first.id:["Swift"]])) }
            }
        }
        let plugin = temp.home.appendingPathComponent(".config/opencode/plugins/island.js")
        let esm = temp.home.appendingPathComponent("plugin.mjs")
        try FileManager.default.copyItem(at:plugin,to:esm)
        let example = temp.home.appendingPathComponent("mock.mjs")
        try Data(openCodeTest.utf8).write(to:example)
        let result = try launch(URL(fileURLWithPath:node),[example.path],"",profile:temp)
        XCTAssertEqual(result.trimmingCharacters(in:.whitespacesAndNewlines),"ok")
        wait(for:[approvals,questions],timeout:1)
    }

    func testHermesHooksInLocalMockHost() throws {
        let profile = try TemporaryProfile()
        let manager = HookManager(home:profile.home,helperURL:try command())
        try manager.install("hermes")
        let bridge = IslandBridge(home:profile.home)
        defer { bridge.stop() }
        let input = expectation(description:"Hermes prompt"), done = expectation(description:"Hermes reply")
        try bridge.start { event,reply in
            XCTAssertNil(reply)
            XCTAssertEqual(event.agent,"hermes")
            if event.prompt == "Synthetic prompt" { input.fulfill() }
            if event.phase == .completed && event.message == "Synthetic response" { done.fulfill() }
        }
        let host = """
        import runpy,sys
        hooks = {}
        class Registry:
            def register_hook(self, name, callback):
                hooks[name] = callback
        runpy.run_path(sys.argv[1])['register'](Registry())
        hooks['pre_llm_call'](session_id='h',user_message='Synthetic prompt')
        hooks['post_llm_call'](session_id='h',assistant_response='Synthetic response')
        """
        let path = profile.home.appendingPathComponent(".hermes/plugins/island/__init__.py")
        _ = try launch(URL(fileURLWithPath:"/usr/bin/python3"),["-I","-c",host,path.path],"",profile:profile)
        wait(for:[input,done],timeout:1,enforceOrder:true)
    }
}

private let openCodeTest = #"""
import island from './plugin.mjs'
const responses = new Set()
const pause = () => new Promise(resolve => setTimeout(resolve, 30))
const server = await island.server({directory:'/tmp',client:{
  permission:{reply:async args => {if (args.reply === 'once' && args.requestID === 'p1') responses.add('p1')}},
  question:{reply:async args => {if (args.answers[0][0] === 'Swift') responses.add('q1')}}
}})
await server.event({event:{type:'permission.asked',properties:{sessionID:'a',id:'p1',permission:'Bash',metadata:{command:'swift test'}}}})
await server.event({event:{type:'question.asked',properties:{sessionID:'a',id:'q1',questions:[{question:'Language?',options:[{label:'Swift'}]}]}}})
const cleanup = await island.setup({
  location:{directory:'/tmp'},
  event:{subscribe:async function* () {
    yield {type:'permission.asked',data:{sessionID:'b',requestID:'p2'}}
    yield {type:'form.created',data:{sessionID:'b',formID:'f2'}}
  }},
  permission:{
    get:async () => ({action:'read',resources:['readme.md']}),
    reply:async values => {if (values.decision === 'once' && values.requestID === 'p2') responses.add('p2')}
  },
  session:{form:{
    get:async () => ({title:'Form',fields:[{key:'language',type:'string'}]}),
    reply:async values => {if (values.answer.language === 'Swift' && values.formID === 'f2') responses.add('f2')}
  }}
})
for (let i = 0; i < 150 && responses.size < 4; i++) await pause()
cleanup()
if (responses.size !== 4) throw new Error('Missing bridge responses')
console.log('ok')
"""#
