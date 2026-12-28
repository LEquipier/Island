import XCTest
import Foundation
import Darwin
import IslandCore
@testable import IslandMonitor

final class InteractionSafetyTests: XCTestCase {
    private let thread = "3f9b5a96-97d2-4a11-8ad8-dbd40fd56317"
    private let heading = "Would you like to run the following command?"
    private func candidate(_ phase: IslandPhase = .approval) -> IslandEvent {
        IslandEvent(agent:"codex",sessionID:thread,phase:phase,cwd:"/tmp/Example",title:"Test example",
                    tool:"exec_command",command:"printf fixture",
                    metadata:["source":"log","hostBundleID":JumpHost.codex,"readOnly":"true","jumpOnly":"true"])
    }

    private func dialog(_ buttons: [String] = ["Allow once","Deny"], texts: [String]? = nil, ids: Set<String>? = nil, bundle: String = JumpHost.codex) -> DesktopDialog {
        DesktopDialog(bundle:bundle,pid:892,windowTitle:"Test example",identifiers:ids ?? ["codex://threads/"+thread],
                      texts:texts ?? [heading,"printf fixture"],buttons:buttons)
    }

    func testExplicitOneTimeChoiceOnly() throws {
        let result = try XCTUnwrap(DesktopDecision.match(dialog(),candidates:[candidate()]))
        XCTAssertEqual(result.button(for:.init(.allow)),"Allow once")
        XCTAssertEqual(result.button(for:.init(.deny)),"Deny")
        XCTAssertNil(result.button(for:.init(.allowSession)))
        XCTAssertNil(result.button(for:.init(.passthrough)))
        XCTAssertNil(result.button(for:.init(.feedback,text:"revise")))
        XCTAssertNil(result.button(for:.init(.answer,text:"yes")))
        XCTAssertNil(result.event.metadata["allowSession"])
        XCTAssertNil(result.event.metadata["jumpOnly"])
        XCTAssertEqual(result.event.metadata["source"],"desktop")
        XCTAssertEqual(result.event.phase,.approval)
    }

    func testAmbiguousAndChangedRequestsAreNeverActionable() throws {
        let event = candidate()
        let other = UUID().uuidString
        XCTAssertNil(DesktopDecision.match(dialog(ids:["codex://threads/"+other]),candidates:[event]))
        XCTAssertNil(DesktopDecision.match(dialog(ids:[thread,other]),candidates:[event]))
        XCTAssertNil(DesktopDecision.match(dialog(),candidates:[event,event]))
        XCTAssertNil(DesktopDecision.match(dialog(["Allow always","Deny"]),candidates:[event]))
        XCTAssertNil(DesktopDecision.match(dialog(["Allow once","Allow once","Deny"]),candidates:[event]))
        XCTAssertNil(DesktopDecision.match(dialog(["Allow once","Deny","Full access"]),candidates:[event]))
        XCTAssertNil(DesktopDecision.match(dialog(texts:["Run something",event.command]),candidates:[event]))
        XCTAssertNil(DesktopDecision.match(dialog(texts:[heading,event.command+" changed"]),candidates:[event]))
        XCTAssertNil(DesktopDecision.match(dialog(texts:[heading,event.command,"Other command"]),candidates:[event]))
        XCTAssertNil(DesktopDecision.match(dialog(bundle:JumpHost.claude),candidates:[event]))
        XCTAssertNil(DesktopDecision.match(dialog(bundle:"org.example.fake"),candidates:[event]))
        var modified = event
        modified.metadata["remote"] = "server"
        XCTAssertNil(DesktopDecision.match(dialog(),candidates:[modified]))
        modified = event; modified.metadata["source"] = "hook"
        XCTAssertNil(DesktopDecision.match(dialog(),candidates:[modified]))
        modified = event; modified.metadata["parentID"] = other
        XCTAssertNil(DesktopDecision.match(dialog(),candidates:[modified]))
        modified = event; modified.metadata["requestID"] = "pending-hook"
        XCTAssertNil(DesktopDecision.match(dialog(),candidates:[modified]))
        modified = event; modified.command = "echo ••••"
        XCTAssertNil(DesktopDecision.match(dialog(texts:[heading,modified.command]),candidates:[modified]))
        XCTAssertNil(DesktopDecision.match(dialog(ids:[]),candidates:[candidate(.working)]))
        XCTAssertNotNil(DesktopDecision.match(dialog(ids:[]),candidates:[event]))
    }

    func testQuestionRequiresExactMatchingOptions() throws {
        var event = candidate(.question)
        event.questions = [IslandQuestion(id:"target",question:"Which workspace?",options:[.init("A"),.init("B")])]
        let request = dialog(["A","B"],texts:["Which workspace?"])
        let result = try XCTUnwrap(DesktopDecision.match(request,candidates:[event]))
        XCTAssertEqual(result.button(for:.init(.answer,text:"A",answers:["target":["A"]])),"A")
        XCTAssertNil(result.button(for:.init(.answer,text:"A",answers:["target":["B"]])))
        XCTAssertNil(result.button(for:.init(.answer,text:"C",answers:["target":["C"]])))
        XCTAssertNil(result.button(for:.init(.answer,answers:["target":["A","B"]])))
        XCTAssertNil(result.button(for:.init(.allow)))
        XCTAssertEqual(result.event.questions.first?.allowText,false)
        XCTAssertNil(DesktopDecision.match(dialog(["A","C"],texts:["Which workspace?"]),candidates:[event]))
        event.questions[0].multiSelect = true
        XCTAssertNil(DesktopDecision.match(request,candidates:[event]))
    }

    func testNoInteractionWithoutStart() {
        let monitor = DesktopRequestMonitor(sink:{_,_ in XCTFail("Monitor should be disabled")}, fallback:{_ in XCTFail("No jump expected")})
        monitor.observe(candidate())
        monitor.stop()
    }

    func testValidateFullLineageAndRejectPIDReuseWithoutSendingSignals() throws {
        let now = Date()
        let base = UInt64(now.timeIntervalSince1970 * 1_000_000) - 30_000_000
        let root = ProcessIdentity(pid:810001,parent:1,started:base,name:"codex")
        let shell = ProcessIdentity(pid:810002,parent:root.pid,started:base+4_000_000,name:"zsh")
        let server = ProcessIdentity(pid:810003,parent:shell.pid,started:base+6_000_000,name:"node")
        let table = [root.pid:root,shell.pid:shell,server.pid:server]
        var event = candidate()
        event.metadata["pid"] = String(root.pid)
        event.metadata["pidStartedMS"] = root.startedMS
        let tasks = BackgroundTasks.scan(events:[event,event],table:table,now:now,directory:{_ in "/tmp/Example"},listeners:{_ in [8000:"127.0.0.1"]})
        XCTAssertTrue(tasks.isEmpty, "An ambiguous session owner cannot be an actionable target.")
        let matched = BackgroundTasks.scan(events:[event],table:table,now:now,directory:{_ in "/tmp/Example"},listeners:{$0 == server ? [8000:"127.0.0.1"] : [:]})
        let task = try XCTUnwrap(matched.first)
        XCTAssertTrue(task.canStop)
        XCTAssertEqual(task.ports,[8000])
        XCTAssertEqual(task.localURL(port:8000)?.absoluteString,"http://127.0.0.1:8000")
        XCTAssertNil(task.localURL(port:9001))
        XCTAssertNoThrow(try BackgroundTasks.validateStop(task,confirmed:true,lookup:{table[$0]},directory:{_ in "/tmp/Example"}))
        XCTAssertThrowsError(try BackgroundTasks.validateStop(task,confirmed:false,lookup:{table[$0]},directory:{_ in "/tmp/Example"}))
        XCTAssertThrowsError(try BackgroundTasks.validateStop(task,confirmed:true,lookup:{table[$0]},directory:{_ in "/different"}))
        var reused = table
        reused[shell.pid] = ProcessIdentity(pid:shell.pid,parent:root.pid,started:shell.started+1,name:"zsh")
        XCTAssertThrowsError(try BackgroundTasks.validateStop(task,confirmed:true,lookup:{reused[$0]},directory:{_ in "/tmp/Example"}))
        event.metadata["remote"] = "host"
        XCTAssertTrue(BackgroundTasks.scan(events:[event],table:table,now:now,directory:{_ in "/tmp/Example"},listeners:{_ in [8000:"127.0.0.1"]}).isEmpty)
    }

    func testStandaloneServerIsReadOnlyAndOnlyLoopbackAddressesCanOpen() throws {
        let now = Date()
        let server = ProcessIdentity(pid:872345,parent:1,started:UInt64(now.timeIntervalSince1970*1_000_000)-10_000_000,name:"node")
        let items = BackgroundTasks.scan(events:[candidate()],table:[server.pid:server],now:now,
                                         directory:{_ in "/tmp/Example"},listeners:{_ in [1234:"192.0.2.1",5678:"[::1]"]})
        let task = try XCTUnwrap(items.first)
        XCTAssertFalse(task.canStop)
        XCTAssertNil(task.localURL(port:1234))
        XCTAssertEqual(task.localURL(port:5678)?.absoluteString,"http://[::1]:5678")
        XCTAssertThrowsError(try BackgroundTasks.validateStop(task,confirmed:true,lookup:{_ in server},directory:{_ in "/tmp/Example"}))
    }

    func testReadOwnProcessAndRealEphemeralLoopbackListener() throws {
        let pid = getpid()
        let identity = try XCTUnwrap(ProcessIdentity.get(pid))
        XCTAssertEqual(identity.uid,getuid())
        XCTAssertEqual(identity.pid,pid)
        XCTAssertEqual(ProcessIdentity.all()[pid],identity)
        let fd = Darwin.socket(AF_INET,SOCK_STREAM,0)
        XCTAssertGreaterThanOrEqual(fd,0)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr:inet_addr("127.0.0.1"))
        address.sin_port = 0
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to:&address){ pointer in
            pointer.withMemoryRebound(to:sockaddr.self,capacity:1){ Darwin.bind(fd,$0,size) }
        }
        XCTAssertEqual(bound,0)
        XCTAssertEqual(Darwin.listen(fd,1),0)
        let status = withUnsafeMutablePointer(to:&address){ pointer in
            pointer.withMemoryRebound(to:sockaddr.self,capacity:1){ getsockname(fd,$0,&size) }
        }
        XCTAssertEqual(status,0)
        let port = Int(UInt16(bigEndian:address.sin_port))
        XCTAssertGreaterThan(port,0)
        XCTAssertEqual(identity.listeners()[port],"127.0.0.1")
    }
}
