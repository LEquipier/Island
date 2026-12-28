import XCTest
import CoreImage
import Foundation
import Network
import IslandCore
@testable import IslandCompanion

final class EphemeralSecrets: CompanionSecrets {
    var data: [UUID: Data] = [:]
    func read(_ id: UUID) throws -> Data {
        guard let key = data[id] else { throw CompanionFailure.storage }
        return key
    }
    func insert(_ key: Data, id: UUID) throws { data[id] = key }
    func remove(_ id: UUID) throws { data[id] = nil }
}

final class CompanionFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("IslandCompanionTests-" + UUID().uuidString, isDirectory:true)
    init() throws { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]) }
    deinit { try? FileManager.default.removeItem(at: root) }
    func event() -> IslandEvent {
        IslandEvent(agent:"codex", sessionID:"local-id", phase:.approval, cwd:root.path, title:"Review",
                    prompt:"Prepare example", message:"Allow this sample command?", tool:"Bash", command:"printf fixture",
                    model:"example-model", metadata:["source":"hook","requestID":"secret-local-request","pid":"13131"])
    }
    func session() -> IslandSession {
        let event = event()
        var session = IslandSession(event:event)
        session.pending = [event]
        return session
    }
}

final class TransportTests: XCTestCase {
    func testPrivateLinkRejectsPublicAndMalformedAddresses() throws {
        for value in ["localhost", "127.0.0.1", "0.0.0.0", "172.32.2.1", "8.8.8.8", "::1", "192.168.1.999", "10.0.0.01", "127.0.0.1%lo0", "192.168.1.2:8080"] {
            XCTAssertNil(PrivateLink.address(value),value)
        }
        for value in ["10.0.0.2","172.16.1.2","172.31.250.1","192.168.5.120"] {
            XCTAssertNotNil(PrivateLink.address(value),value)
        }
        XCTAssertEqual(PrivateLink.address("127.0.0.1",allowLoopback:true),.loopback)
        XCTAssertThrowsError(try PeerChannel.dial(host:"127.0.0.1",port:8080,id:UUID(),secret:PrivateLink.secret))
        XCTAssertThrowsError(try PeerChannel.dial(host:"8.8.8.8",port:443,id:UUID(),secret:PrivateLink.secret))
        XCTAssertThrowsError(try LinkTLS.parameters(id:UUID(),secret:Data(count:3),server:true))
        let server = try LinkTLS.parameters(id:UUID(),secret:PrivateLink.secret,server:true)
        XCTAssertTrue(server.acceptLocalOnly)
        XCTAssertTrue(server.preferNoProxies)
        XCTAssertFalse(server.includePeerToPeer)
    }

    @MainActor func testQRCanBeDecodedAndExpires() throws {
        let now = Date()
        let invite = CompanionInvite(host:"192.168.100.15",port:59871,name:"测试 Mac",secret:PrivateLink.secret,expiresAt:now.addingTimeInterval(100))
        let value = try invite.encode()
        XCTAssertEqual(try CompanionInvite.parse(value,now:now),invite)
        XCTAssertThrowsError(try CompanionInvite.parse(value,now:now.addingTimeInterval(121)))
        XCTAssertThrowsError(try CompanionInvite.parse("https://example.invalid",now:now))
        let image = try XCTUnwrap(CompanionSettingsView.qr(invite))
        let detector = try XCTUnwrap(CIDetector(ofType:CIDetectorTypeQRCode,context:CIContext(),options:[CIDetectorAccuracy:CIDetectorAccuracyHigh]))
        let input = CIImage(cgImage:image)
        let padded = input.composited(over:CIImage(color:.white).cropped(to:input.extent.insetBy(dx:-40,dy:-40)))
        let scanned = try XCTUnwrap(detector.features(in:padded).first as? CIQRCodeFeature)
        XCTAssertTrue(scanned.messageString == value)
        XCTAssertTrue(try CompanionInvite.parse(scanned.messageString ?? "", now: now) == invite)
    }

    func testFramesBoundLengthAndRoundTrip() throws {
        let packet = PeerPacket.propose(.init(invitationID:UUID(),name:"iPhone",confirmation:"064512"))
        let encoded = try PeerFrame.frame(packet,maximum:PeerFrame.upLimit)
        XCTAssertEqual(try PeerFrame.length(encoded.prefix(4),maximum:PeerFrame.upLimit),encoded.count - 4)
        XCTAssertEqual(try JSONDecoder().decode(PeerPacket.self,from:encoded.dropFirst(4)),packet)
        XCTAssertThrowsError(try PeerFrame.frame(packet,maximum:5))
        XCTAssertThrowsError(try PeerFrame.length(Data([0,0,0,0]),maximum:100))
        XCTAssertThrowsError(try PeerFrame.length(Data([255,255,255,255]),maximum:100))
        XCTAssertThrowsError(try PeerFrame.length(Data([0,0]),maximum:100))
    }

    @MainActor func testDefaultOffCreatesNoListenerOrFiles() throws {
        let fixture = try CompanionFixture()
        var count = 0
        let secrets = EphemeralSecrets()
        let center = CompanionCenter(root:fixture.root,secrets:secrets,addressProvider:{ count += 1;return [] },loopbackForTesting:true)
        center.start()
        center.update([fixture.session()])
        center.beginPairing()
        XCTAssertNil(center.invitation)
        XCTAssertTrue(secrets.data.isEmpty)
        XCTAssertEqual(count,0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:fixture.root.path).isEmpty)
        center.stop()
    }

    @MainActor private func until(_ label: String, seconds: Double = 4, _ condition: () -> Bool) async throws {
        let stop = Date().addingTimeInterval(seconds)
        while !condition() && Date() < stop { try await Task.sleep(for:.milliseconds(20)) }
        if !condition() {
            XCTFail(label)
            throw CompanionFailure.connection
        }
    }

    /// Both peers are test objects, both ends bind to the IPv4 loopback device,
    /// the Keychain is replaced with an in-memory stub and no app button is pressed.
    @MainActor func testSyntheticLoopbackEnrollmentConfirmationGrantAndRevocation() async throws {
        let fixture = try CompanionFixture()
        let secrets = EphemeralSecrets()
        let center = CompanionCenter(root:fixture.root,secrets:secrets,addressProvider:{ [.init(interface:"lo0",ip:"127.0.0.1")] },loopbackForTesting:true)
        center.start()
        defer { center.stop() }
        center.setEnabled(true)
        center.beginPairing()
        try await until("loopback listener did not start") { center.invitation != nil }
        let invite = try XCTUnwrap(center.invitation)
        let channel = try PeerChannel.dial(host:invite.host,port:invite.port,id:invite.id,secret:invite.secret,loopbackForTesting:true)
        var enrolled: CompanionEnrollment?
        channel.start(ready:{ channel.send(.propose(.init(invitationID:invite.id,name:"Fixture phone",confirmation:"445721"))) },
                      packet:{ if case .paired(let peer) = $0 { enrolled = peer } },closed:{_ in })
        defer { channel.close() }
        try await until("no confirmation pending") { center.proposal != nil }
        XCTAssertEqual(center.proposal?.confirmation,"445721")
        XCTAssertNil(enrolled)
        XCTAssertEqual(secrets.data.count,0)
        center.approvePairing()
        try await until("pairing confirmation failed") { enrolled != nil }
        let phone = try XCTUnwrap(enrolled)
        XCTAssertEqual(center.pairedCount,1)
        XCTAssertGreaterThanOrEqual(phone.port,1024)
        XCTAssertFalse(phone.secret == invite.secret)
        XCTAssertTrue(secrets.data[phone.id] == phone.secret)
        let config = try Data(contentsOf:fixture.root.appendingPathComponent("companion.json"))
        XCTAssertNil(config.range(of:Data(phone.secret.base64EncodedString().utf8)))
        XCTAssertNil(config.range(of:Data(invite.secret.base64EncodedString().utf8)))
        let persisted = CompanionPreferences.load(root:fixture.root)
        XCTAssertEqual(persisted.devices.first?.id,phone.id)
        let session = fixture.session()
        var replies = 0
        center.onReply = { key, id, answer in
            XCTAssertEqual(key,session.id)
            XCTAssertEqual(id,session.current.requestID)
            XCTAssertEqual(answer.action,.allow)
            replies += 1
            return true
        }
        center.update([session])
        var latest: PhoneSnapshot?
        var revoked = false
        var receipts = [PhoneReceipt]()
        let connection = try PeerChannel.dial(host:phone.host,port:phone.port,id:phone.id,secret:phone.secret,loopbackForTesting:true)
        defer { connection.close() }
        connection.start(ready:{ connection.send(.join(phone.id)) },packet:{ packet in
            switch packet {
            case .snapshot(let snapshot): latest = snapshot
            case .receipt(let receipt): receipts.append(receipt)
            case .revoked: revoked = true
            default:break
            }
        },closed:{_ in })
        try await until("joined phone saw no status snapshot") { latest != nil }
        XCTAssertEqual(center.connectedCount,1)
        let summary = try XCTUnwrap(latest?.sessions.first)
        XCTAssertFalse(summary.canReply)
        XCTAssertEqual(summary.prompt,"")
        XCTAssertNil(summary.permit)
        center.setAccess(.init(details:true,replies:true),id:phone.id)
        try await until("device grant was not applied") { latest?.sessions.first?.canReply == true }
        let card = try XCTUnwrap(latest?.sessions.first)
        let action = PhoneAction(kind:.reply,session:card.id,permit:try XCTUnwrap(card.permit),reply:.init(.allow))
        connection.send(.action(action))
        try await until("no acknowledgement") { receipts.count == 1 }
        XCTAssertEqual(replies,1)
        XCTAssertTrue(receipts[0].success)
        connection.send(.action(action))
        try await until("replayed action was not rejected") { receipts.count == 2 }
        XCTAssertFalse(receipts[1].success)
        XCTAssertEqual(replies,1)
        center.revoke(phone.id)
        try await until("revoked device did not disconnect") { revoked }
        XCTAssertTrue(secrets.data.isEmpty)
        XCTAssertEqual(center.pairedCount,0)
        XCTAssertEqual(center.connectedCount,0)
    }
}
