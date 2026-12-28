import CoreServices
import Foundation
import XCTest
import IslandCore
@testable import IslandMonitor

final class IncrementalMonitorTests: XCTestCase {
    private let created = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)
    private let modified = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
    private let removed = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)

    func testDuplicateWritesOnlyReadNotifiedLogsAndHeartbeatCatchesMissedChanges() throws {
        let fx = try MonitorFixture()
        let aID = UUID().uuidString, bID = UUID().uuidString
        let a = try fx.codexFile(aID)
        let b = try fx.codexFile(bID)
        let start = try fx.lines([["type": "event_msg", "payload": ["type": "task_started"]]])
        let finish = try fx.lines([["type": "event_msg", "payload": ["type": "task_complete", "last_agent_message": "Done"]]])
        try start.write(to: a)
        try start.write(to: b)
        var scanner = fx.scanner()
        XCTAssertEqual(scanner.poll().count, 2)
        try fx.append(finish, to: a)
        try fx.append(finish, to: b)
        var batch = MonitorChanges()
        for _ in 0..<20 { scanner.collect(path: a.path, flags: modified, into: &batch) }
        XCTAssertEqual(batch.files.count, 1)
        XCTAssertFalse(batch.rediscover)
        XCTAssertEqual(scanner.poll(changes: batch).map(\.sessionID), [aID])
        XCTAssertEqual(scanner.bytesRead, finish.count)
        XCTAssertEqual(scanner.trackedEvents["codex:" + bID]?.phase, .working)
        XCTAssertTrue(scanner.poll(changes: batch).isEmpty)
        XCTAssertEqual(scanner.bytesRead, 0)
        XCTAssertEqual(scanner.poll().map(\.sessionID), [bID])
        XCTAssertEqual(scanner.bytesRead, finish.count)
    }

    func testKnownWALChangesUpdateOnlyTheirStoreAndKeepExistingLogs() throws {
        let fx = try MonitorFixture()
        let id = UUID().uuidString, otherID = UUID().uuidString
        let log = try fx.codexFile(id)
        let db = try fx.database(".codex/state_5.sqlite", sql: """
            CREATE TABLE threads (id TEXT, updated_at INTEGER, title TEXT, cwd TEXT);
            INSERT INTO threads VALUES ('\(id)',\(Int(fx.time.timeIntervalSince1970)),'Old','/tmp/demo');
            """)
        try fx.lines([["type": "event_msg", "payload": ["type": "task_started"]]]).write(to: log)
        var scanner = fx.scanner()
        XCTAssertEqual(scanner.poll().first?.title, "Old")
        let new = try fx.codexFile(otherID)
        try fx.lines([["type": "event_msg", "payload": ["type": "task_started"]]]).write(to: new)
        try fx.database(".codex/state_5.sqlite", sql: "UPDATE threads SET title='Updated'")
        var batch = MonitorChanges()
        for flags in [created, modified, removed] {
            scanner.collect(path: db.path + "-wal", flags: flags, into: &batch)
        }
        XCTAssertEqual(batch.files.count, 1)
        XCTAssertFalse(batch.rediscover)
        let changes = scanner.poll(changes: batch)
        XCTAssertEqual(changes.map(\.title), ["Updated"])
        XCTAssertEqual(scanner.bytesRead, 0)
        scanner.collect(path: new.path, flags: created, into: &batch)
        XCTAssertTrue(batch.rediscover)
        XCTAssertEqual(scanner.poll(changes: batch).map(\.sessionID), [otherID])
    }

    func testDroppedEventsAndRootChangesTriggerDiscoveryButUnrelatedFilesDoNot() throws {
        let fx = try MonitorFixture()
        var scanner = fx.scanner()
        _ = scanner.poll()
        var batch = MonitorChanges()
        scanner.collect(path: "/tmp/index.db-shm", flags: created, into: &batch)
        scanner.collect(path: "/tmp/unknown.json", flags: created, into: &batch)
        scanner.collect(path: "/tmp/unknown.jsonl", flags: modified, into: &batch)
        XCTAssertTrue(batch.isEmpty)
        scanner.collect(path: fx.root.appendingPathComponent("monitor-roots.json").path, flags: modified, into: &batch)
        XCTAssertTrue(batch.rediscover)
        batch = MonitorChanges()
        scanner.collect(path: "", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped), into: &batch)
        XCTAssertTrue(batch.rediscover)
    }

    func testAtomicReplacementReusesThePathButRenameAwayTriggersDiscovery() throws {
        let fx = try MonitorFixture()
        let log = try fx.codexFile(UUID().uuidString)
        try fx.lines([["type": "event_msg", "payload": ["type": "task_started"]]]).write(to: log)
        var scanner = fx.scanner()
        XCTAssertEqual(scanner.poll().first?.phase, .working)
        let finished = try fx.lines([["type": "event_msg", "payload": ["type": "task_complete"]]])
        try finished.write(to: log, options: .atomic)
        let renamed = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)
        var batch = MonitorChanges()
        scanner.collect(path: log.path, flags: renamed | removed, into: &batch)
        XCTAssertFalse(batch.rediscover)
        XCTAssertEqual(scanner.poll(changes: batch).first?.phase, .completed)
        try FileManager.default.moveItem(at: log, to: fx.path("archived.log"))
        scanner.collect(path: log.path, flags: renamed, into: &batch)
        XCTAssertTrue(batch.rediscover)
    }

    func testRemoteActivityDoesNotAccelerateLocalProcessDiscovery() {
        let now = Date()
        var index = ProcessIndex()
        var remote = IslandEvent(agent: "codex", sessionID: "remote", phase: .working, timestamp: now)
        remote.metadata["remote"] = "other-host"
        var events = [remote.key: remote]
        var snapshots = 0
        func refresh(_ seconds: Double, force: Bool = false) {
            index.enrich(&events, now: now.addingTimeInterval(seconds), include: nil, force: force) {
                snapshots += 1
                return [:]
            }
        }
        refresh(0)
        refresh(5)
        XCTAssertEqual(snapshots, 1)
        let local = IslandEvent(agent: "codex", sessionID: "local", phase: .working, timestamp: now)
        events[local.key] = local
        refresh(6)
        refresh(7)
        XCTAssertEqual(snapshots, 2)
        refresh(8, force: true)
        XCTAssertEqual(snapshots, 3)
    }
}
