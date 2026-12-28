import IslandCore
import IslandIntegrations
import XCTest

@testable import IslandRemote

final class RemoteTests: XCTestCase {
    func testHostAndPorts() throws {
        let h = try RemoteHost.parse("ssh://builder@example.org:2022")
        XCTAssertEqual(h.username, "builder")
        XCTAssertEqual(h.host, "example.org")
        XCTAssertEqual(h.port, 2022)
        XCTAssertEqual(h.formAddress, "builder@example.org:2022")
        XCTAssertEqual(try RemoteHost.parse("ssh://[::1]:2217").formAddress, "[::1]:2217")
        XCTAssertEqual(try RemoteHost.parse("studio").address, "studio")
        let args = try h.arguments(for: "read")
        XCTAssertEqual(args.suffix(3), ["--", "builder@example.org", "read"])
        XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
        XCTAssertFalse(args.contains("ForwardAgent=yes"))
    }
    func testInvalidAddress() {
        for value in [
            "", "user:password@example.org", " -oProxyCommand=touch", "host;pwd", "ssh://host/tmp", "user@host:99999",
            "host|x", "a@b?ask=1", "ssh://bad%20host", "a b", "host:0", "host:$(x)",
        ] {
            XCTAssertThrowsError(try RemoteHost.parse(value), value)
        }
        var h = RemoteHost()
        h.host = "localhost"
        h.proxy = "jump,evil"
        XCTAssertThrowsError(try h.validate())
        h.proxy = "jump"
        h.container = "demo; date"
        XCTAssertThrowsError(try h.validate())
    }
    func testProbeAndTemplateSelection() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let content = #"{"claude":{"agent":"claude","name":"Claude Code","folder":".claude","binaries":["claude"]}}"#
        try Data(content.utf8).write(to: folder.appendingPathComponent("hooks.json"))
        let b = RemoteBundle(folder: folder)
        let h = try RemoteHost.parse("host")
        let probed = try b.parseProbe(
            Data("island-os=Linux\nisland-cpu=x86_64\nagent=claude\nagent=unknown\n".utf8), host: h)
        XCTAssertEqual(probed.platform, "linux-amd64")
        XCTAssertEqual(probed.detected, ["claude"])
        XCTAssertEqual(probed.selected, ["claude"])
        XCTAssertNoThrow(try b.configuration(probed))
        XCTAssertThrowsError(try b.parseProbe(Data("bad data".utf8), host: h))
        XCTAssertThrowsError(try b.binary("../any"))
    }
    func testRemoteIdentityIsScoped() throws {
        var h = try RemoteHost.parse("host")
        h.selected = ["claude"]
        let msg =
            #"{"Kind":"event","ID":"42","Source":"claude","Observe":false,"Pane":"%4","Pid":2,"TTY":"/dev/pts/1","Body":{"session_id":"abc","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"pwd"},"pid":42,"hostBundleID":"com.apple.Terminal","localPID":1234,"localTTY":"/dev/ttys001"}}"#
        let p = try RemotePacket(
            data: Data(msg.utf8), host: h, root: FileManager.default.temporaryDirectory, connection: UUID())
        let e = try XCTUnwrap(p.events.first)
        XCTAssertEqual(e.sessionID, "remote-\(h.id.uuidString):abc")
        XCTAssertEqual(e.metadata["remote"], "host")
        XCTAssertEqual(e.metadata["remotePane"], "%4")
        XCTAssertNil(e.metadata["hostBundleID"])
        XCTAssertNil(e.metadata["localPID"])
        XCTAssertNil(e.metadata["localTTY"])
        XCTAssertNil(e.metadata["pid"])
        XCTAssertEqual(e.metadata["requestID"], p.token)
        XCTAssertNotNil(p.token)
        h.observeOnly = true
        let observed = try RemotePacket(
            data: Data(msg.utf8), host: h, root: FileManager.default.temporaryDirectory, connection: UUID())
        XCTAssertNil(observed.token)
        XCTAssertEqual(observed.events.first?.metadata["jumpOnly"], "true")
        h.selected = []
        XCTAssertThrowsError(
            try RemotePacket(
                data: Data(msg.utf8), host: h, root: FileManager.default.temporaryDirectory, connection: UUID()))
    }
    func testRateLimitOptIn() throws {
        var h = try RemoteHost.parse("server")
        h.selected = ["codex"]
        let msg = Data(#"{"Kind":"usage","ID":"2","Source":"codex","Body":{"primary":{"used_percent":23}}}"#.utf8)
        let file = FileManager.default.temporaryDirectory
        XCTAssertThrowsError(try RemotePacket(data: msg, host: h, root: file, connection: UUID()))
        h.remoteUsage = true
        let p = try RemotePacket(data: msg, host: h, root: file, connection: UUID())
        XCTAssertEqual(p.events.first?.metadata["account"], "server")
        XCTAssertNotNil(p.events.first?.metadata["usageJSON"])
    }
}

extension RemoteTests {
    func testLocalMarkerIsRequiredForRemoteJump() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        var host = try RemoteHost.parse("dev@server:2200")
        host.configured = true
        try RemoteLogin.persist([host], root: root)
        let token = UUID()
        let argv = try RemoteLogin.arguments(host, token: token)
        XCTAssertEqual(argv.prefix(3), ["-t", "-o", "ForwardAgent=no"])
        XCTAssertTrue(argv.last?.contains(token.uuidString) == true)
        XCTAssertEqual(argv[argv.count - 2], "dev@server")
        let mark = RemoteLogin.Mark(
            id: token, host: host.id, pid: getpid(), start: 42,
            attributes: ["tty": "/dev/ttys011", "hostBundleID": "com.apple.Terminal"])
        let file = root.appendingPathComponent("ssh/\(token.uuidString).json")
        try JSONEncoder().encode(mark).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertTrue(RemoteLogin.attributes(mark: token.uuidString, host: host, root: root).isEmpty)
        XCTAssertTrue(RemoteLogin.attributes(mark: "../../tmp", host: host, root: root).isEmpty)
        XCTAssertEqual(RemoteLogin.run(arguments: ["list"], root: root), 0)
    }
    func testDockerRoutingAndQuoting() throws {
        var h = try RemoteHost.parse("developer@buildbox")
        h.container = "work-1"
        let (_, args) = try h.invocation("printf '%s' hello", ssh: URL(fileURLWithPath: "/usr/bin/ssh"))
        XCTAssertEqual(args.last, "docker exec -i work-1 sh -c 'printf '\\''%s'\\'' hello'")
        h.container = "work; pwd"
        XCTAssertThrowsError(try h.invocation("uname", ssh: URL(fileURLWithPath: "/usr/bin/ssh")))
    }
}
