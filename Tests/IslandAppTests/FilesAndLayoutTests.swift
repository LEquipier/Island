import AppKit
import Foundation
import IslandCompanion
import IslandCore
import SwiftUI
import XCTest

@testable import IslandApp

final class FilesAndLayoutTests: XCTestCase {
    func testLocalPreviewOnlyReadsReferencedFiles() throws {
        let fm = FileManager.default
        let project = URL(fileURLWithPath: "/tmp/IslandFolder-\(UUID().uuidString)")
        try fm.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: project) }
        for file in ["file.md", "not-listed.txt", ".hidden.txt", "secret.txt", "report.txt"] {
            try Data((file == "report.txt" ? "password = invalid" : "## Example").utf8).write(
                to: project.appendingPathComponent(file))
        }
        try fm.createSymbolicLink(
            at: project.appendingPathComponent("link.txt"),
            withDestinationURL: project.appendingPathComponent("file.md"))
        var e = IslandEvent(
            agent: "claude", sessionID: "id", phase: .completed, cwd: project.path, message: "[notes](file.md)",
            metadata: ["source": "log", "files": #"["link.txt",".hidden.txt","secret.txt","report.txt"]"#])
        let content = try LocalPreview.read("file.md", event: e)
        XCTAssertEqual(content.text, "## Example")
        for file in ["not-listed.txt", "link.txt", ".hidden.txt", "secret.txt", "report.txt", "../hidden.txt"] {
            XCTAssertThrowsError(try LocalPreview.read(file, event: e), file)
        }
        e.metadata["remote"] = "host"
        XCTAssertThrowsError(try LocalPreview.read("file.md", event: e))
    }
    func testLatestTurnFileNamesAreCombinedAndReset() {
        var b = SessionBoard()
        var e = IslandEvent(
            agent: "codex", sessionID: "head", phase: .working, metadata: ["turnID": "one", "files": #"["one.swift"]"#])
        b.ingest(e)
        e.metadata["files"] = #"["two.swift","one.swift"]"#
        b.ingest(e)
        e.phase = .completed
        e.metadata["files"] = nil
        b.ingest(e)
        XCTAssertEqual(b.visible.first?.event.metadata["files"], #"["two.swift","one.swift"]"#)
        e.phase = .working
        e.metadata["turnID"] = "two"
        b.ingest(e)
        XCTAssertNil(b.visible.first?.event.metadata["files"])
    }

    func testNotchRendersAllCriticalStatesOffscreen() async throws {
        try await MainActor.run {
            _ = NSApplication.shared
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(
                "IslandFrames-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: base) }
            let model = IslandModel(preview: true)
            let g = NotchGeometry(
                screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32, desiredWidth: 648)
            model.geometry = g
            for scene in [DemoScene.compact, .approval, .question, .plan, .team, .completion, .queue] {
                scene.seed(model)
                var h: CGFloat = 0
                model.geometryChanged = { h = $0 }
                let url = base.appendingPathComponent(scene.rawValue + ".png")
                try PreviewRenderer.save(
                    NotchView(model: model), size: .init(width: 680, height: 580), at: url, scale: 1)
                let pixels = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
                XCTAssertEqual(pixels.pixelsWide, 680)
                let center = pixels.colorAt(x: 340, y: 10)
                XCTAssertGreaterThan(center?.alphaComponent ?? 0, 0.95)
                if scene == .compact {
                    XCTAssertEqual(h, 33, accuracy: 1)
                    XCTAssertLessThan(pixels.colorAt(x: 0, y: 16)?.alphaComponent ?? 1, 0.02)
                    XCTAssertGreaterThan(pixels.colorAt(x: 144, y: 16)?.alphaComponent ?? 0, 0.92)
                } else {
                    XCTAssertGreaterThan(h, 116, scene.rawValue)
                    XCTAssertLessThanOrEqual(h, 540, scene.rawValue)
                    XCTAssertGreaterThan(pixels.colorAt(x: 18, y: 31)?.alphaComponent ?? 0, 0.94)
                }
            }
        }
    }
}
