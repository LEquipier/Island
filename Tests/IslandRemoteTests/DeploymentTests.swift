import Foundation
import XCTest
@testable import IslandRemote

final class DeploymentTests: XCTestCase {
    @MainActor func testOnlyVerifiedSetupCanConnectAndFailedSetupCanBeCleanedUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "Tests.Remote." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let fake = root.appendingPathComponent("mock-ssh")
        let reply = root.appendingPathComponent("reply")
        let script = """
        #!/bin/sh
        cat >/dev/null
        for command do :; done
        case "$command" in
          *configure) cat "$(dirname "$0")/reply" ;;
          *uninstall*|*'rm "$d/bin/island-remote"'*) touch "$(dirname "$0")/removed" ;;
          *) echo 'island.remote/1 test' ;;
        esac
        """
        try Data(script.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        try Data(#"{"claude":{}}"#.utf8).write(to: root.appendingPathComponent("hooks.json"))
        try Data("fixture".utf8).write(to: root.appendingPathComponent("island-remote-linux-amd64"))
        func makeCenter() -> RemoteCenter {
            RemoteCenter(root: root, defaults: defaults, bundleURL: root, sshExecutable: fake,
                         sink: { _,_ in }, cancel: { _ in }, usage: { _ in })
        }
        let center = makeCenter()
        var host = try RemoteHost.parse("example.invalid")
        host.selected = ["claude"]
        host.platform = "linux-amd64"
        for invalid in ["garbage", #"{"configured":0}"#, #"{"configured":true}"#] {
            try Data(invalid.utf8).write(to: reply)
            do {
                try await center.deploy(host, connectAfter: false)
                XCTFail("Accepted invalid confirmation")
            } catch {}
            let restored = try XCTUnwrap(makeCenter().hosts.first)
            XCTAssertFalse(restored.configured)
            XCTAssertTrue(restored.deployed.isEmpty)
            XCTAssertFalse(restored.connected)
            var changed = restored
            changed.host = "elsewhere.invalid"
            XCTAssertThrowsError(try center.validate(changed))
        }
        let pending = try XCTUnwrap(center.hosts.first)
        XCTAssertTrue(pending.hasRemoteSetup)
        try Data(#"{"configured":1}"#.utf8).write(to: reply)
        await center.remove(pending, forget: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("removed").path))
        XCTAssertEqual(center.hosts.count, 1)
        try Data(#"{"configured":0}"#.utf8).write(to: reply)
        await center.remove(pending, forget: false)
        XCTAssertFalse(try XCTUnwrap(center.hosts.first).hasRemoteSetup)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("removed").path))
        try Data(#"{"configured":1}"#.utf8).write(to: reply)
        try await center.deploy(host, connectAfter: false)
        let saved = try XCTUnwrap(makeCenter().hosts.first)
        XCTAssertTrue(saved.configured)
        XCTAssertEqual(saved.deployed, center.version)
    }
}
