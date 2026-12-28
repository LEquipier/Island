import Foundation
import IslandCore
import XCTest

@testable import IslandRemote

final class TransportTests: XCTestCase {
    func testBrokenReaderDoesNotExitApplication() throws {
        let p = Pipe()
        try p.fileHandleForReading.close()
        XCTAssertThrowsError(try PipeWriter.send(Data([1]), to: p.fileHandleForWriting, timeout: 0.1))
    }
    func testBackpressureHasDeadline() throws {
        let p = Pipe()
        let begin = Date()
        XCTAssertThrowsError(
            try PipeWriter.send(Data(repeating: 65, count: 1_048_576), to: p.fileHandleForWriting, timeout: 0.05))
        XCTAssertLessThan(Date().timeIntervalSince(begin), 1)
    }
    func testRegionalSourceAlias() throws {
        var host = try RemoteHost.parse("build")
        host.selected = ["trae-cn"]
        let payload = Data(
            #"{"Kind":"event","Source":"trae","ID":"42","Event":"SessionStart","Body":{"session_id":"t"}}"#.utf8)
        let frame = try RemotePacket(
            data: payload, host: host, root: FileManager.default.temporaryDirectory, connection: UUID())
        XCTAssertEqual(frame.events.first?.agent, "trae")
    }
    func testRemoteHelperToMacRoundTrip() async throws {
        let fm = FileManager.default
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        #if arch(arm64)
        let binary = project.appendingPathComponent(".build-remote/island-remote-darwin-arm64")
        #else
        let binary = project.appendingPathComponent(".build-remote/island-remote-darwin-amd64")
        #endif
        guard fm.isExecutableFile(atPath: binary.path) else { throw XCTSkip("Build the helper with Scripts/remote.sh") }
        let path = URL(fileURLWithPath: "/tmp/is-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: path) }
        let local = path.appendingPathComponent("fake-ssh")
        let fake = """
            #!/bin/sh
            export HOME='\(path.path)'
            exec ./island-remote serve local
            """.replacingOccurrences(of: "exec ./island-remote", with: "exec '\(path.path)/island-remote'")
        try Data(fake.utf8).write(to: local)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: local.path)
        let exe = path.appendingPathComponent("island-remote")
        try fm.copyItem(at: binary, to: exe)
        let ready = expectation(description: "Remote ready")
        let arrived = expectation(description: "Remote approval request")
        var host = try RemoteHost.parse("test-host")
        host.selected = ["claude"]
        let stream = try SSHStream(
            host: host, root: path, peer: UUID(), executable: local,
            sink: { event, reply in
                XCTAssertEqual(event.metadata["source"], "ssh")
                XCTAssertEqual(event.metadata["remote"], "test-host")
                XCTAssertEqual(event.command, "echo test")
                XCTAssertEqual(event.phase, .approval)
                XCTAssertNotNil(reply)
                reply?(.init(.deny, text: "Test declined"))
                arrived.fulfill()
            }, cancel: { _ in }, usage: { _ in }, status: { _, isReady, _ in if isReady { ready.fulfill() } })
        try stream.start()
        defer { stream.stop() }
        await fulfillment(of: [ready], timeout: 6)
        let child = Process()
        let input = Pipe()
        let output = Pipe()
        child.executableURL = exe
        child.arguments = ["--source", "claude", "--event", "PermissionRequest"]
        child.environment = ["HOME": path.path]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        let json = #"{"session_id":"check","tool_name":"Bash","tool_input":{"command":"echo test"}}"#
        try PipeWriter.send(Data(json.utf8), to: input.fileHandleForWriting, timeout: 1)
        try input.fileHandleForWriting.close()
        await fulfillment(of: [arrived], timeout: 5)
        DispatchQueue.global().asyncAfter(deadline: .now() + 4) { if child.isRunning { child.terminate() } }
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        let raw = output.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: raw, as: UTF8.self)
        XCTAssertTrue(text.contains("Test declined"))
        XCTAssertTrue(text.contains("deny"))
    }
}
