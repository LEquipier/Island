import XCTest
import Foundation
import SQLite3
import IslandCore
@testable import IslandMonitor

final class MonitorFixture {
    let home: URL
    var root: URL { home.appendingPathComponent(".island") }
    let time: Date
    var milliseconds: Int { Int(time.timeIntervalSince1970 * 1000) }

    init() throws {
        time = Date()
        home = FileManager.default.temporaryDirectory.appendingPathComponent("IslandMonitor-" + UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    func scanner(options: SessionMonitorOptions = .init(processDiscovery: false)) -> SessionScanner {
        SessionScanner(home: home, root: root, options: options)
    }

    func path(_ relative: String) throws -> URL {
        let file = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return file
    }

    func codexFile(_ id: String) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy/MM/dd"
        return try path(".codex/sessions/" + formatter.string(from: time) + "/rollout-" + id + ".jsonl")
    }

    func lines(_ values: [Object]) throws -> Data {
        var data = Data()
        for row in values {
            data.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
            data.append(10)
        }
        return data
    }

    func append(_ data: Data, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    @discardableResult func database(_ relative: String, sql: String) throws -> URL {
        let file = try path(relative)
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK, let db else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            XCTFail(String(cString: sqlite3_errmsg(db)))
            throw CocoaError(.fileWriteUnknown)
        }
        return file
    }
}
