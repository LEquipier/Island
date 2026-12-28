import XCTest
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import IslandCore
@testable import IslandCompanion

final class FileAccessTests: XCTestCase {
    private func example(_ fixture: CompanionFixture, references: [String]) throws -> IslandEvent {
        var event = fixture.event()
        event.metadata["files"] = String(decoding:try JSONEncoder().encode(references),as:UTF8.self)
        return event
    }

    func testExplicitReferencesOnlyAndFolderMustBeAuthorized() throws {
        let fixture = try CompanionFixture()
        let directory = fixture.root.appendingPathComponent("example",isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let project = try SharedProject(directory)
        try Data("Some text".utf8).write(to:directory.appendingPathComponent("test.md"))
        try Data("Not mentioned".utf8).write(to:directory.appendingPathComponent("other.md"))
        let event = try example(fixture,references:["example/test.md"])
        XCTAssertTrue(CompanionFiles.permits(event:event,projects:[]).isEmpty)
        let files = CompanionFiles.permits(event:event,projects:[project])
        XCTAssertEqual(files.count,1)
        let permit = try XCTUnwrap(files.first)
        XCTAssertEqual(permit.document.name,"test.md")
        XCTAssertEqual(try CompanionFiles.preview(permit).bytes,Data("Some text".utf8))
        XCTAssertEqual(CompanionFiles.permits(event:event,projects:[project],prior:files),files)
        var updated = event
        updated.metadata["remote"] = "example"
        XCTAssertTrue(CompanionFiles.permits(event:updated,projects:[project]).isEmpty)
        let changed = directory.appendingPathComponent("test.md")
        try Data("Changed".utf8).write(to:changed,options:.atomic)
        XCTAssertThrowsError(try CompanionFiles.preview(permit))
    }

    func testHiddenSecretsHardlinksSymlinksAndParentPathsExcluded() throws {
        let fixture = try CompanionFixture()
        let root = fixture.root
        let outside = try CompanionFixture()
        let project = try SharedProject(root)
        let valid = root.appendingPathComponent("safe.md")
        try Data("a".utf8).write(to:valid)
        let names = [".env","account.txt","id_rsa.txt","secrets.json","private_key.md","Login.txt","session_token.txt","credentials.yaml","server.pem","binary.bin"]
        for name in names { try Data("secret".utf8).write(to:root.appendingPathComponent(name)) }
        let symlink = root.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at:symlink,withDestinationURL:valid)
        let linkDir = root.appendingPathComponent("linked-folder")
        try FileManager.default.createSymbolicLink(at:linkDir,withDestinationURL:outside.root)
        try Data("outside".utf8).write(to:outside.root.appendingPathComponent("outside.md"))
        try FileManager.default.linkItem(at:valid,to:root.appendingPathComponent("alias.md"))
        let references = names + ["link.md","alias.md","safe.md","linked-folder/outside.md","../outside.md","../.ssh/key.txt","/etc/hosts"]
        let event = try example(fixture,references:references)
        XCTAssertTrue(CompanionFiles.permits(event:event,projects:[project]).isEmpty)
        XCTAssertThrowsError(try SharedProject(linkDir))
        XCTAssertThrowsError(try SharedProject(root,home:root))
        XCTAssertThrowsError(try SharedProject(root.deletingLastPathComponent(),home:root))
    }

    func testRejectKnownSensitiveContentEvenWithSafeName() throws {
        let fx = try CompanionFixture()
        try Data("api_key = example-credential".utf8).write(to:fx.root.appendingPathComponent("notes.md"))
        let item = try XCTUnwrap(CompanionFiles.permits(event:example(fx,references:["notes.md"]),projects:[SharedProject(fx.root)]).first)
        XCTAssertThrowsError(try CompanionFiles.preview(item))
    }

    func testMarkdownLinkAndOpaquePreviewRequest() throws {
        let fx = try CompanionFixture()
        let project = try SharedProject(fx.root)
        try Data("sample".utf8).write(to:fx.root.appendingPathComponent("qa summary.md"))
        var event = fx.event()
        event.message = "[QA summary](qa%20summary.md) [ignored](https://outside.example.test/file.md)"
        let session = IslandSession(event:event)
        let policy = PhoneAccess(details:true,files:true)
        var board = CompanionBoard()
        let cards = board.snapshot([session],name:"Mac",access:policy,projects:[project],allowFollowUp:{_ in false},replyHandler:false)
        let card = try XCTUnwrap(cards.sessions.first)
        XCTAssertEqual(card.documents.count,1)
        let doc = try XCTUnwrap(card.documents.first)
        XCTAssertEqual(doc.name,"qa summary.md")
        let request = PhoneAction(kind:.preview,session:card.id,permit:try XCTUnwrap(card.permit),document:doc.id)
        var forged = request
        forged.id = UUID()
        forged.document = UUID()
        XCTAssertThrowsError(try board.accept(forged,sessions:[session],access:policy,projects:[project]))
        var unshared = request
        unshared.id = UUID()
        XCTAssertThrowsError(try board.accept(unshared,sessions:[session],access:policy,projects:[]))
        guard case .preview(let permit) = try board.accept(request,sessions:[session],access:policy,projects:[project]) else {
            XCTFail("Expected a preview")
            return
        }
        XCTAssertTrue(board.validPreview(request,sessions:[session],permit:permit))
        board.invalidate()
        XCTAssertFalse(board.validPreview(request,sessions:[session],permit:permit))
    }

    func testImagesAndPDFSendOnlyRasterPreview() throws {
        let fx = try CompanionFixture()
        let color = CGColorSpaceCreateDeviceRGB()
        let canvas = try XCTUnwrap(CGContext(data:nil,width:32,height:32,bitsPerComponent:8,bytesPerRow:0,space:color,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(CGColor(red:0.1,green:0.2,blue:0.6,alpha:1))
        canvas.fill(CGRect(x:0,y:0,width:32,height:32))
        let image = try XCTUnwrap(canvas.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(fx.root.appendingPathComponent("color.png") as CFURL,UTType.png.identifier as CFString,1,nil))
        CGImageDestinationAddImage(destination,image,nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        var frame = CGRect(x:0,y:0,width:64,height:64)
        let pdf = try XCTUnwrap(CGContext(fx.root.appendingPathComponent("sample.pdf") as CFURL,mediaBox:&frame,nil))
        pdf.beginPDFPage(nil)
        pdf.draw(image,in:frame)
        pdf.endPDFPage()
        pdf.closePDF()
        let documents = try CompanionFiles.permits(event:example(fx,references:["sample.pdf","color.png"]),projects:[SharedProject(fx.root)])
        XCTAssertEqual(documents.count,2)
        for item in documents {
            let bytes = try CompanionFiles.preview(item).bytes
            let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData,nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        }
    }
}
