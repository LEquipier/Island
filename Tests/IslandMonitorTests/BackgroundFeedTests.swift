import Foundation
import IslandCore
import XCTest

@testable import IslandMonitor

final class BackgroundFeedTests: XCTestCase {
    @MainActor func testOneSnapshotServesEveryVisibleRowAndStopsWithThePanel() async throws {
        let now = Date()
        let server = ProcessIdentity(
            pid: 672901, parent: 1,
            started: UInt64(now.timeIntervalSince1970 * 1_000_000) - 12_000_000, name: "node")
        let events = (0..<120).map {
            IslandEvent(agent: "codex", sessionID: "session-\($0)", phase: .working, cwd: "/Projects/\($0)")
        }
        var scans = 0
        let captured = expectation(description: "One scan")
        let feed = BackgroundTaskFeed { events in
            scans += 1
            captured.fulfill()
            return BackgroundTasks.scan(
                events: events, table: [server.pid: server], now: now,
                directory: { _ in "/Projects/5" }, listeners: { _ in [8000: "127.0.0.1"] })
        }
        let watcher = Task { await feed.watch(events) }
        await fulfillment(of: [captured], timeout: 2)
        for event in events {
            let tasks = feed.tasks(for: event.key)
            XCTAssertEqual(tasks.count, event.key == events[5].key ? 1 : 0)
        }
        XCTAssertEqual(feed.tasks(for: nil).map(\.eventKey), [events[5].key])
        XCTAssertEqual(scans, 1)
        watcher.cancel()
        await watcher.value
        XCTAssertTrue(feed.tasks(for: nil).isEmpty)
        XCTAssertTrue(feed.tasks(for: events[5].key).isEmpty)
        await feed.refresh()
        XCTAssertEqual(scans, 1)
    }

    @MainActor func testReorderingAndTranscriptEditsDoNotRestartTheScan() async {
        var a = IslandEvent(agent: "codex", sessionID: "a", phase: .working, cwd: "/Projects/One")
        let b = IslandEvent(agent: "codex", sessionID: "b", phase: .working, cwd: "/Projects/Two")
        let ids = BackgroundTaskFeed.identities([a, b])
        a.message = "updated"
        a.command = "echo done"
        a.timestamp.addTimeInterval(1)
        XCTAssertEqual(BackgroundTaskFeed.identities([b, a]), ids)
        a.metadata["pidStartedMS"] = "42"
        XCTAssertNotEqual(BackgroundTaskFeed.identities([a, b]), ids)
        a.metadata["demo"] = "1"
        var remote = b
        remote.metadata["remote"] = "server"
        let feed = BackgroundTaskFeed { _ in
            XCTFail("No eligible local events")
            return []
        }
        await feed.watch([a, remote])
        XCTAssertTrue(feed.tasks.isEmpty)
        XCTAssertFalse(feed.refreshing)
    }

    func testSharedDirectoryIsAmbiguousWithoutVerifiedLineage() throws {
        let now = Date()
        let base = UInt64(now.timeIntervalSince1970 * 1_000_000) - 30_000_000
        let agent = ProcessIdentity(pid: 679001, parent: 1, started: base, name: "codex")
        let server = ProcessIdentity(pid: 679002, parent: agent.pid, started: base + 6_000_000, name: "node")
        let project = "/Projects/Example"
        var a = IslandEvent(agent: "codex", sessionID: "a", phase: .working, cwd: project)
        let b = IslandEvent(agent: "codex", sessionID: "b", phase: .working, cwd: project)
        func scan() -> [BackgroundTaskInfo] {
            BackgroundTasks.scan(
                events: [a, b], table: [agent.pid: agent, server.pid: server], now: now,
                directory: { _ in project }, listeners: { _ in [6040: "127.0.0.1"] })
        }
        XCTAssertTrue(scan().isEmpty)
        a.metadata = ["pid": "\(agent.pid)", "pidStartedMS": agent.startedMS]
        XCTAssertEqual(scan().map(\.eventKey), [a.key])
        XCTAssertTrue(try XCTUnwrap(scan().first).canStop)
    }

    @MainActor func testLateScanCannotPutOldCommandsIntoAReplacementPanel() async {
        let start = expectation(description: "Old task requested")
        let event = IslandEvent(agent: "claude", sessionID: "a", phase: .working, cwd: "/Projects/One")
        var release: CheckedContinuation<[BackgroundTaskInfo], Never>?
        let feed = BackgroundTaskFeed { _ in
            await withCheckedContinuation { token in
                release = token
                start.fulfill()
            }
        }
        let first = Task { await feed.watch([event]) }
        await fulfillment(of: [start], timeout: 2)
        await feed.watch([])
        let server = ProcessIdentity(pid: 662951, parent: 1, started: 12_000_000, name: "node")
        let items = BackgroundTasks.scan(
            events: [event], table: [server.pid: server], now: Date(),
            directory: { _ in event.cwd }, listeners: { _ in [8000: "127.0.0.1"] })
        XCTAssertEqual(items.count, 1)
        release?.resume(returning: items)
        await first.value
        XCTAssertTrue(feed.tasks.isEmpty)
        XCTAssertFalse(feed.refreshing)
    }
}
