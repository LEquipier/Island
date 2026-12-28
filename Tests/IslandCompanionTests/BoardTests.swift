import XCTest
import Foundation
import IslandCore
@testable import IslandCompanion

final class BoardTests: XCTestCase {
    private let full = PhoneAccess(details:true,replies:true,followUps:true,files:true)

    func testRedactedDefaultDoesNotExposeContentOrLocalIdentifiers() throws {
        let fixture = try CompanionFixture()
        var board = CompanionBoard()
        let view = board.snapshot([fixture.session()],name:"Mac",access:.init(),projects:[],allowFollowUp:{_ in true},replyHandler:true)
        let card = try XCTUnwrap(view.sessions.first)
        XCTAssertFalse(card.canReply)
        XCTAssertFalse(card.canFollowUp)
        XCTAssertNil(card.permit)
        XCTAssertTrue(card.command.isEmpty && card.message.isEmpty && card.prompt.isEmpty)
        let data = try JSONEncoder().encode(view)
        let text = try XCTUnwrap(String(data:data,encoding:.utf8))
        for value in ["secret-local-request","local-id","/private/","/var/","13131","printf fixture","Prepare example"] {
            XCTAssertFalse(text.contains(value))
        }
    }

    func testGrantBoundToVersionExpiryAndDevice() throws {
        let fixture = try CompanionFixture()
        var board = CompanionBoard()
        var other = CompanionBoard()
        let session = fixture.session()
        let start = Date()
        let card = try XCTUnwrap(board.snapshot([session],name:"Mac",access:full,projects:[],allowFollowUp:{_ in false},replyHandler:true,now:start).sessions.first)
        let permit = try XCTUnwrap(card.permit)
        let request = PhoneAction(kind:.reply,session:card.id,permit:permit,reply:.init(.allow))
        _ = other.snapshot([session],name:"Mac",access:full,projects:[],allowFollowUp:{_ in true},replyHandler:true,now:start)
        XCTAssertThrowsError(try other.accept(request,sessions:[session],access:full,projects:[]))
        XCTAssertThrowsError(try board.accept(request,sessions:[session],access:.init(),projects:[]))
        XCTAssertThrowsError(try board.accept(request,sessions:[session],access:full,projects:[],now:start.addingTimeInterval(130)))
        var changed = session
        changed.pending[0].command = "printf changed"
        XCTAssertThrowsError(try board.accept(request,sessions:[changed],access:full,projects:[]))
        let action = try board.accept(request,sessions:[session],access:full,projects:[],now:start)
        XCTAssertEqual(action,.reply(session.current,"secret-local-request",.init(.allow)))
        XCTAssertThrowsError(try board.accept(request,sessions:[session],access:full,projects:[]))
        let duplicate = PhoneAction(kind:.reply,session:card.id,permit:permit,reply:.init(.allow))
        XCTAssertThrowsError(try board.accept(duplicate,sessions:[session],access:full,projects:[]))
        let next = board.snapshot([session],name:"Mac",access:full,projects:[],allowFollowUp:{_ in false},replyHandler:true,now:start.addingTimeInterval(110))
        XCTAssertFalse(try XCTUnwrap(next.sessions.first).canReply)
    }

    func testNoUnattendedOrUntrustedApprovals() throws {
        let fixture = try CompanionFixture()
        let source = fixture.event()
        XCTAssertFalse(CompanionBoard.validate(.init(.allowSession),event:source))
        XCTAssertFalse(CompanionBoard.validate(.init(.passthrough),event:source))
        XCTAssertFalse(CompanionBoard.validate(.init(.allow,text:"approve all"),event:source))
        var board = CompanionBoard()
        for key in ["source","remote","jumpOnly","readOnly","sensitive","long","missing"] {
            var session = fixture.session()
            switch key {
            case "source": session.pending[0].metadata["source"] = "desktop"
            case "remote": session.pending[0].metadata["remote"] = "remote"
            case "jumpOnly", "readOnly": session.pending[0].metadata[key] = "true"
            case "sensitive": session.pending[0].command = "request --api_key=fixture-secret-value"
            case "long": session.pending[0].command = String(repeating:"a",count:5700)
            default: session.pending = []
            }
            let cards = board.snapshot([session],name:"Mac",access:full,projects:[],allowFollowUp:{_ in false},replyHandler:true)
            XCTAssertFalse(try XCTUnwrap(cards.sessions.first).canReply,key)
        }
        let value = PhonePrivacy.safe("Authorization: Bearer unit-test-value",limit:100)
        XCTAssertEqual(value,"••••")
    }

    func testQuestionValidationRejectsUnknownAnswersAndUnexpectedText() throws {
        let fixture = try CompanionFixture()
        var event = fixture.event()
        event.phase = .question
        event.questions = [
            .init(id:"first",question:"Pick",options:[.init("One"),.init("Two")],multiSelect:true,allowText:false),
            .init(id:"second",question:"Write",allowText:true)
        ]
        XCTAssertTrue(CompanionBoard.validate(.init(.answer,text:"One, Two, Value",answers:["first":["One","Two"],"second":["Value"]]),event:event))
        XCTAssertFalse(CompanionBoard.validate(.init(.answer,text:"Other, Value",answers:["first":["Other"],"second":["Value"]]),event:event))
        XCTAssertFalse(CompanionBoard.validate(.init(.answer,text:"One, Value",answers:["first":["One"],"second":["Value","Other"]]),event:event))
        XCTAssertFalse(CompanionBoard.validate(.init(.answer,text:"One, Wrong",answers:["first":["One"],"second":["Value"]]),event:event))
        XCTAssertFalse(CompanionBoard.validate(.init(.allow),event:event))
        event.phase = .plan
        XCTAssertTrue(CompanionBoard.validate(.init(.feedback,text:"Please revise"),event:event))
        XCTAssertFalse(CompanionBoard.validate(.init(.feedback,text:"\0"),event:event))
    }

    func testFollowUpsOnlyWhenCapabilityAvailableAndLocal() throws {
        var board = CompanionBoard()
        var event = IslandEvent(agent:"claude",sessionID:"fixture-thread",phase:.completed,metadata:["source":"log"])
        var session = IslandSession(event:event)
        let disabled = board.snapshot([session],name:"Mac",access:full,projects:[],allowFollowUp:{_ in false},replyHandler:true)
        XCTAssertFalse(try XCTUnwrap(disabled.sessions.first).canFollowUp)
        let card = try XCTUnwrap(board.snapshot([session],name:"Mac",access:full,projects:[],allowFollowUp:{_ in true},replyHandler:true).sessions.first)
        XCTAssertTrue(card.canFollowUp)
        let request = PhoneAction(kind:.followUp,session:card.id,permit:try XCTUnwrap(card.permit),text:"Continue")
        XCTAssertEqual(try board.accept(request,sessions:[session],access:full,projects:[]),.followUp(event,"Continue"))
        event.metadata["remote"] = "host"
        session = .init(event:event)
        let remote = board.snapshot([session],name:"Mac",access:full,projects:[],allowFollowUp:{_ in true},replyHandler:true)
        XCTAssertFalse(try XCTUnwrap(remote.sessions.first).canFollowUp)
    }
}

extension BoardTests {
    func testSnapshotOnlyCountsDistinctLiveSessionsIncludingOnesPastTheLimit() {
        var board = CompanionBoard()
        let rows = (0..<82).map { IslandSession(event: .init(agent:"codex", sessionID:String($0), phase:.working)) }
        let ended = IslandSession(event: .init(agent:"claude", sessionID:"old", phase:.ended))
        let snapshot = board.snapshot([ended, rows[0]] + rows, name:"Demo", access:.init(), projects:[],
                                      allowFollowUp:{_ in false}, replyHandler:false)
        XCTAssertEqual(snapshot.sessions.count, 80)
        XCTAssertEqual(snapshot.totalCount, 82)
        XCTAssertEqual(Set(snapshot.sessions.map(\.id)).count, 80)
    }
}
