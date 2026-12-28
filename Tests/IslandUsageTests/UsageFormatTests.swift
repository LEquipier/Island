import Foundation
import XCTest
import SQLite3
@testable import IslandUsage

final class UsageFormatTests: XCTestCase {
    func testZstdGeminiHermesAndOpenCodeFixtures() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func file(_ name: String) throws -> URL {
            let url = home.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return url
        }
        func createDB(_ path: URL, _ sql: String) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        let hermes = try file(".hermes/state.db")
        try createDB(hermes, """
            CREATE TABLE sessions(id TEXT, started_at INTEGER, model TEXT, input_tokens INTEGER, output_tokens INTEGER,
            cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, actual_cost_usd REAL, estimated_cost_usd REAL, message_count INTEGER);
            INSERT INTO sessions VALUES('s',1790000000,'fixture',10,20,15,6,9,0.015,0.026,3);
            """)
        let openCode = try file(".local/share/opencode/opencode.db")
        try createDB(openCode, """
            CREATE TABLE message(session_id TEXT, time_created INTEGER, data TEXT);
            INSERT INTO message VALUES('x',1790000000000,'{"role":"assistant","modelID":"test","tokens":{"input":10,"output":12,"cache":{"read":2,"write":4},"reasoning":3},"cost":0.17}');
            """)
        let gemini = try file(".gemini/tmp/project/chats/session-sample.json")
        try Data(#"{"messages":[{"type":"gemini","tokens":{"input":25,"cached":2,"output":5,"thoughts":4}}]}"#.utf8).write(to: gemini)
        let dsh = try file(".dsh/sessions/sample.zstd")
        let zstd = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"].first(where: FileManager.default.isExecutableFile(atPath:))
        if let zstd {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: zstd)
            child.arguments = ["-q", "-o", dsh.path, "-"]
            let pipe = Pipe()
            child.standardInput = pipe
            try child.run()
            pipe.fileHandleForWriting.write(Data(#"{"type":"assistant/message","time":1790000000000,"data":{"usage":{"inputTokens":51,"outputTokens":14}}}"#.utf8))
            try pipe.fileHandleForWriting.close()
            child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0)
        }
        let index = UsageIndex(home: home, root: home.appendingPathComponent(".island"))
        let result = await index.scan(full: true, budget: 20)
        let items = try XCTUnwrap(result)
        XCTAssertEqual(items.unreadable, 0)
        XCTAssertEqual(items.buckets.first(where: { $0.provider == "hermes" })?.tokens.total, 60)
        XCTAssertEqual(items.buckets.first(where: { $0.provider == "hermes" })?.estimatedCost, 0.015)
        XCTAssertEqual(items.buckets.first(where: { $0.provider == "opencode" })?.tokens.total, 31)
        XCTAssertEqual(items.buckets.first(where: { $0.provider == "gemini" })?.tokens.total, 34)
        if zstd != nil { XCTAssertEqual(items.buckets.first(where: { $0.provider == "dsh" })?.tokens.total, 65) }
    }

    func testProviderDisplayDoesNotShowStalePlanAsZero() throws {
        XCTAssertNil(ProviderDecoder.codex(["primary": ["resets_at":1835000000]], account: "", now: .now))
        let data: [String: Any] = ["rate_limits": [
            "five_hour": ["used_percentage": 39.12, "resets_at": 1851111000] as [String:Any],
            "spend_limit": ["used_percentage": 15,"used_usd": 6.0, "limit_usd": 40.0, "period":"monthly"] as [String:Any]
        ]]
        let reading = try XCTUnwrap(ProviderDecoder.claude(data, account: "test", now: .now))
        XCTAssertEqual(reading.summary(remaining: true, style: .pair), "61% · 85%")
        XCTAssertEqual(reading.summary(style: .single), "39%")
        XCTAssertEqual(reading.summary(style: .stacked), "39%\n15%")
        XCTAssertEqual(reading.windows.last?.amount?.value, 6)
    }
}
