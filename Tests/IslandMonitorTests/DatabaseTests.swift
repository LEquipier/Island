import XCTest
import Foundation
import SQLite3
import IslandCore
@testable import IslandMonitor

final class DatabaseTests: XCTestCase {
    private let orcaFile = "Library/Application Support/orca/agent-session-domain.db"

    func testOrcaNativeThreadMergesCodexAndRemovesClosedTabAfterGracePeriod() throws {
        let fx = try MonitorFixture()
        let id = UUID().uuidString
        let file = try fx.codexFile(id)
        try fx.lines([
            ["type":"session_meta","payload":["id":id,"cwd":"/tmp/Repos/Example","originator":"orca_desktop"]],
            ["type":"event_msg","payload":["type":"user_message","message":"Build"]],
            ["type":"turn_context","payload":["model":"fixture-model"]]
        ]).write(to: file)
        try fx.database(orcaFile, sql: """
            CREATE TABLE agent_session_tabs(tab_id TEXT,session_id TEXT);
            CREATE TABLE agent_session_records(session_id TEXT,record_json TEXT);
            CREATE TABLE journal_chat_state(session_id TEXT,epoch INTEGER,last_sequence INTEGER,last_activity_at INTEGER);
            CREATE TABLE journal_items(session_id TEXT,epoch INTEGER,ordinal INTEGER,root INTEGER,hidden INTEGER,sequence INTEGER,kind TEXT,lifecycle_state TEXT,message_role TEXT,payload_json TEXT);
            INSERT INTO agent_session_tabs VALUES('tab-unit','native-id');
            INSERT INTO agent_session_records VALUES('native-id','{"provider":"codex","location":{"executionHostId":"local","workspaceKind":"git-worktree","workspaceId":"r::/tmp/Repos/Example"},"providerHandleChain":[{"handle":{"threadId":"\(id)"}}],"conversationName":"Demo tab","lastTurn":{"state":"open","prompt":"Build native prompt"},"updatedAt":\(fx.milliseconds)}');
            INSERT INTO journal_chat_state VALUES('native-id',1,9,\(fx.milliseconds));
            INSERT INTO journal_items VALUES('native-id',1,1,1,0,1,'turn','running',NULL,'{"body":{"contextUsage":{"used":{"usedTokens":80,"windowTokens":200}}}}');
            INSERT INTO journal_items VALUES('native-id',1,2,1,0,2,'diff','completed',NULL,'{"body":{"path":"test.swift","patch":{"head":"@@ demo"}}}');
            INSERT INTO journal_items VALUES('native-id',1,3,1,0,3,'approval','pending',NULL,'{"body":{"toolName":"Bash","input":{"command":"printf demo"}}}');
        """)
        var scanner = fx.scanner()
        let events = scanner.poll()
        XCTAssertEqual(events.count,1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.sessionID,id)
        XCTAssertEqual(event.title,"Demo tab")
        XCTAssertEqual(event.phase,.approval)
        XCTAssertEqual(event.command,"printf demo")
        XCTAssertEqual(event.model,"fixture-model")
        XCTAssertEqual(event.metadata["contextPercent"],"40")
        XCTAssertEqual(event.metadata["hostBundleID"],JumpHost.orca)
        XCTAssertEqual(event.metadata["orca_session_id"],"native-id")
        XCTAssertEqual(event.metadata["orca_tab_id"],"tab-unit")
        XCTAssertEqual(event.metadata["transcriptPath"].map { URL(fileURLWithPath:$0).resolvingSymlinksInPath().path },file.resolvingSymlinksInPath().path)
        XCTAssertEqual(event.metadata["files"],#"["test.swift"]"#)
        XCTAssertEqual(event.metadata["jumpOnly"],"true")
        XCTAssertNil(event.requestID)
        try fx.database(orcaFile, sql:"DELETE FROM agent_session_tabs")
        let immediate = scanner.poll(now:fx.time.addingTimeInterval(1),force:true)
        XCTAssertTrue(immediate.isEmpty)
        let after = scanner.poll(now:fx.time.addingTimeInterval(10))
        XCTAssertEqual(after.first?.phase,.ended)
        XCTAssertTrue(scanner.poll(now:fx.time.addingTimeInterval(15)).isEmpty)
    }

    func testReadOnlyStoreRejectsWritesAndSymlinksAndLeavesNoArtifacts() throws {
        let fx = try MonitorFixture()
        let file = try fx.database("demo/records.sqlite",sql:"CREATE TABLE t(id INTEGER); INSERT INTO t VALUES(5);")
        let before = try Data(contentsOf:file)
        let db = try XCTUnwrap(ReadStore(file))
        XCTAssertEqual(db.columns("t"),["id"])
        XCTAssertTrue(db.rows("DELETE FROM t").isEmpty)
        XCTAssertEqual(db.rows("SELECT id FROM t").first?.number("id"),5)
        XCTAssertEqual(try Data(contentsOf:file),before)
        XCTAssertEqual(LocalFile.children(file.deletingLastPathComponent()).count,1)
        let link = try fx.path("alias.sqlite")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
        XCTAssertNil(ReadStore(link))
        XCTAssertNil(LocalFile.read(link,limit:65536))
    }

    func testReadStoreResetsAndRebindsRepeatedQueriesAfterEarlyExit() throws {
        let fx = try MonitorFixture()
        let file = try fx.database("test.db", sql: """
            CREATE TABLE messages(id TEXT, seq INTEGER);
            INSERT INTO messages VALUES ('a', 1), ('a', 2), ('b', 3);
            """)
        let db = try XCTUnwrap(ReadStore(file))
        let query = "SELECT seq FROM messages WHERE id = ? ORDER BY seq"
        XCTAssertEqual(db.rows(query, ["a"], maxRows: 1).first?.number("seq"), 1)
        XCTAssertTrue(db.rows(query, []).isEmpty)
        XCTAssertEqual(db.rows(query, ["b"]).compactMap { $0.number("seq") }, [3])
        XCTAssertEqual(db.rows(query, ["a"]).compactMap { $0.number("seq") }, [1, 2])
    }

    func testHermesMessageStatusModelAndUsage() throws {
        let fx = try MonitorFixture()
        let now = fx.time.timeIntervalSince1970
        try fx.database(".hermes/profiles/sample/state.db",sql:"""
            CREATE TABLE sessions(id TEXT, started_at REAL, ended_at REAL, last_activity_at REAL,title TEXT,source TEXT,cwd TEXT,model TEXT,input_tokens INTEGER,output_tokens INTEGER,hidden INTEGER);
            CREATE TABLE messages(id INTEGER,session_id TEXT,role TEXT,content TEXT,timestamp REAL,tool_calls TEXT,tool_name TEXT,active INTEGER);
            INSERT INTO sessions VALUES('a',\(now-1),NULL,\(now),'Build','cli','/tmp/Unit','hermes-test',116,38,0);
            INSERT INTO sessions VALUES('b',\(now-1),NULL,\(now),'Hidden','cli','/tmp/Unit','hermes-test',1,1,1);
            INSERT INTO messages VALUES(1,'a','user','Question',\(now-1),NULL,NULL,1);
            INSERT INTO messages VALUES(2,'a','assistant','Answer',\(now),NULL,NULL,1);
        """)
        var scanner = fx.scanner()
        let events = scanner.poll()
        XCTAssertEqual(events.count,1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.agent,"hermes")
        XCTAssertEqual(event.phase,.completed)
        XCTAssertEqual(event.prompt,"Question")
        XCTAssertEqual(event.message,"Answer")
        XCTAssertEqual(event.metadata["inputTokens"],"116")
        XCTAssertEqual(event.model,"hermes-test")
    }

    func testOpenCodeV1AndV2DedupAndTasks() throws {
        let fx = try MonitorFixture()
        try fx.database(".local/share/opencode/opencode.db",sql:"""
            CREATE TABLE session(id TEXT, directory TEXT, title TEXT, time_updated INTEGER);
            CREATE TABLE session_v2(id TEXT, directory TEXT, title TEXT, time_updated INTEGER, time_idle INTEGER, time_archived INTEGER);
            CREATE TABLE session_message(session_id TEXT, seq INTEGER, type TEXT, data TEXT);
            CREATE TABLE message(session_id TEXT,id TEXT,time_created INTEGER,data TEXT);
            CREATE TABLE part(message_id TEXT,session_id TEXT,time_created INTEGER,data TEXT);
            CREATE TABLE todo(session_id TEXT,content TEXT,status TEXT,position INTEGER);
            INSERT INTO session VALUES('shared','/tmp/Unit','legacy',\(fx.milliseconds));
            INSERT INTO session VALUES('legacy','/tmp/Unit','classic',\(fx.milliseconds));
            INSERT INTO session_v2 VALUES('shared','/tmp/Unit','new',\(fx.milliseconds),\(fx.milliseconds),NULL);
            INSERT INTO session_v2 VALUES('archived','/tmp/Unit','archived',\(fx.milliseconds),NULL,\(fx.milliseconds));
            INSERT INTO session_message VALUES('shared',1,'user','{"text":"Spec"}');
            INSERT INTO session_message VALUES('shared',2,'assistant','{"model":{"id":"example"},"content":[{"type":"text","text":"Ready"}],"time":{"completed":5}}');
            INSERT INTO todo VALUES('shared','Ship','completed',1);
            INSERT INTO message VALUES('legacy','id_1',2,'{"role":"assistant","time":{"completed":5}}');
            INSERT INTO part VALUES('id_1','legacy',3,'{"type":"text","text":"Classic reply"}');
        """)
        var scanner = fx.scanner()
        let items = scanner.poll()
        XCTAssertEqual(items.count,2)
        let event = try XCTUnwrap(items.first { $0.sessionID == "shared" })
        XCTAssertEqual(event.agent,"opencode")
        XCTAssertEqual(event.phase,.completed)
        XCTAssertEqual(event.title,"new")
        XCTAssertEqual(event.message,"Ready")
        XCTAssertEqual(event.prompt,"Spec")
        XCTAssertEqual(event.model,"example")
        XCTAssertEqual(event.metadata["tasks"],#"[{"status":"completed","title":"Ship"}]"#)
        XCTAssertEqual(items.first { $0.sessionID == "legacy" }?.message,"Classic reply")
    }

    func testCodexIndexDoesNotFabricateASessionOrReadForeignPaths() throws {
        let fx = try MonitorFixture()
        let file = try fx.path("other/rollout-no.jsonl")
        try fx.lines([["type":"event_msg","payload":["type":"task_started"]]]).write(to:file)
        try fx.database(".codex/state_5.sqlite",sql:"""
            CREATE TABLE threads(id TEXT,updated_at INTEGER,cwd TEXT,rollout_path TEXT,title TEXT,archived INTEGER);
            INSERT INTO threads VALUES('outside',\(fx.milliseconds/1000),'/tmp/Example','\(file.path)','Outside',0);
        """)
        var scanner = fx.scanner()
        XCTAssertTrue(scanner.poll().isEmpty)
        XCTAssertEqual(scanner.bytesRead,0)
    }
}
