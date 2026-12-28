import Darwin
import Foundation
import IslandCore
import XCTest
@testable import IslandIntegrations

final class TemporaryProfile {
    let home: URL
    let root: URL
    init(longPath: Bool = false) throws {
        let directory = URL(fileURLWithPath: "/tmp/island-test-\(UUID().uuidString)", isDirectory: true)
        home = directory
        root = (longPath ? directory.appendingPathComponent(String(repeating: "a", count: 120)) : directory).appendingPathComponent(".island")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    deinit {
        let parent = IntegrationPaths(home: home, root: root).socket.deletingLastPathComponent()
        if !parent.path.hasPrefix(home.path + "/"), parent.lastPathComponent.hasPrefix("island-\(geteuid())-") {
            try? FileManager.default.removeItem(at: parent)
        }
        try? FileManager.default.removeItem(at: home)
    }
}

final class IslandBridgeTests: XCTestCase {
    func testRoundTripAndSingleResponse() throws {
        let profile = try TemporaryProfile()
        let server = IslandBridge(home: profile.home)
        defer { server.stop() }
        let client = IslandBridgeClient(home: profile.home)
        let received = expectation(description: "payload")
        try server.start { event, reply in
            XCTAssertEqual(event.sessionID, "a")
            XCTAssertNotNil(event.metadata["requestID"])
            XCTAssertNotNil(reply)
            reply?(IslandReply(.deny, text: "No thanks"))
            reply?(IslandReply(.allow))
            received.fulfill()
        }
        let result = try client.exchange([IslandEvent(agent: "claude", sessionID: "a", phase: .approval)], interactive: true, timeout: 3)
        XCTAssertEqual(result, IslandReply(.deny, text: "No thanks"))
        wait(for: [received], timeout: 1)
        var info = stat()
        XCTAssertEqual(lstat(server.socketURL.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(info.st_uid, geteuid())
    }

    func testParallelRepliesAreIsolated() throws {
        let profile = try TemporaryProfile()
        let server = IslandBridge(home: profile.home)
        defer { server.stop() }
        let client = IslandBridgeClient(home: profile.home)
        try server.start { event, reply in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int.random(in: 0...50))) {
                reply?(IslandReply(.answer, answers: ["q": [event.sessionID]]))
            }
        }
        DispatchQueue.concurrentPerform(iterations: 24) { i in
            do {
                let response = try client.exchange([IslandEvent(agent: "claude", sessionID: "s-\(i)", phase: .question)], interactive: true, timeout: 3)
                XCTAssertEqual(response.answers["q"], ["s-\(i)"])
            } catch { XCTFail(String(describing: error)) }
        }
    }

    func testNonInteractiveOrderAndLongPaths() throws {
        let profile = try TemporaryProfile(longPath: true)
        let server = IslandBridge(home: profile.home, root: profile.root)
        defer { server.stop() }
        let client = IslandBridgeClient(home: profile.home, root: profile.root)
        let working = expectation(description: "tool"), stop = expectation(description: "done")
        try server.start { event, reply in
            XCTAssertNil(reply)
            XCTAssertNil(event.metadata["requestID"])
            if event.phase == .working { working.fulfill() }
            if event.phase == .completed { stop.fulfill() }
        }
        XCTAssertLessThan(client.socketURL.path.utf8.count, 104)
        let events = [IslandPhase.working, .completed].map { IslandEvent(agent: "demo", sessionID: "x", phase: $0, metadata: ["requestID":"bogus"]) }
        XCTAssertEqual(try client.exchange(events), IslandReply(.passthrough))
        wait(for: [working, stop], timeout: 1, enforceOrder: true)
    }

    func testOfflineAndSecondListener() throws {
        let profile = try TemporaryProfile()
        let server = IslandBridge(home: profile.home)
        let other = IslandBridge(home: profile.home)
        defer { server.stop(); other.stop() }
        let client = IslandBridgeClient(home: profile.home)
        let hello = [IslandEvent(agent: "demo", sessionID: "x", phase: .idle)]
        XCTAssertThrowsError(try client.exchange(hello))
        try server.start { _, _ in }
        XCTAssertThrowsError(try other.start { _, _ in })
        XCTAssertEqual(try client.exchange(hello).action, .passthrough)
        server.stop()
        XCTAssertThrowsError(try client.exchange(hello))
        try other.start { _, _ in }
        XCTAssertEqual(try client.exchange(hello).action, .passthrough)
    }

    func testCancellationAfterTimeout() throws {
        let profile = try TemporaryProfile()
        let server = IslandBridge(home: profile.home)
        defer { server.stop() }
        let client = IslandBridgeClient(home: profile.home)
        let cancel = expectation(description: "timeout")
        try server.start(onEvent: { _, _ in }, onCancel: { request in
            XCTAssertNotNil(UUID(uuidString: request))
            cancel.fulfill()
        })
        XCTAssertThrowsError(try client.exchange([IslandEvent(agent: "codex", sessionID: "pending", phase: .approval)], interactive: true, timeout: 1))
        wait(for: [cancel], timeout: 2)
    }

    func testSocketPathNeverOverwritesRegularFileOrSymlink() throws {
        let profile = try TemporaryProfile()
        let server = IslandBridge(home: profile.home)
        try IntegrationFiles.ownedDirectory(server.socketURL.deletingLastPathComponent())
        let data = Data("do not remove".utf8)
        try data.write(to: server.socketURL)
        XCTAssertThrowsError(try server.start { _, _ in })
        XCTAssertEqual(try Data(contentsOf: server.socketURL), data)
        let path = profile.home.appendingPathComponent("mine")
        try FileManager.default.moveItem(at: server.socketURL, to: path)
        try FileManager.default.createSymbolicLink(at: server.socketURL, withDestinationURL: path)
        XCTAssertThrowsError(try server.start { _, _ in })
        XCTAssertEqual(try Data(contentsOf: path), data)
    }
}
