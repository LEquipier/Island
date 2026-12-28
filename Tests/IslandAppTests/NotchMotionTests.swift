import AppKit
import Carbon.HIToolbox
import IslandCore
import QuartzCore
import SwiftUI
import XCTest

@testable import IslandApp

/// These tests sample the shipping NSHostingView without ordering the panel on
/// screen. Geometry preferences alone report the destination on the first frame.
@MainActor private final class MotionFixture {
    let model: IslandModel
    let controller: PanelController
    let compactFrame: NSRect
    var host: NSView { controller.panel.contentView! }
    init(floating: Bool = false, animated: Bool = true, count: Int = 4) {
        _ = NSApplication.shared
        let model = IslandModel(preview: true)
        model.settings.dynamicFusion = !floating
        model.settings.hideFullScreen = false
        model.animatesDemo = animated
        model.demoScene = .compact
        for n in 0..<count {
            model.receive(
                .init(
                    agent: "codex", sessionID: "fixture-\(n)", phase: .working,
                    title: "Project \(n)", prompt: "Review \(n)", tool: "Read", command: "View.swift"))
        }
        self.model = model
        controller = PanelController(model, testing: true)
        controller.start()
        compactFrame = controller.panel.frame
        layout()
    }
    func layout() {
        XCTAssertFalse(controller.panel.isVisible)
        host.layoutSubtreeIfNeeded()
        CATransaction.flush()
    }
    func close() {
        controller.stop()
        model.coordinator.finish()
    }

    struct Outline {
        let width, height, top, offset: CGFloat
    }
    func sample() throws -> Outline {
        layout()
        let width = Int(host.bounds.width)
        let height = Int(host.bounds.height)
        let pixels = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bitmapFormat: [], bytesPerRow: width * 4, bitsPerPixel: 32))
        pixels.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: pixels)
        let data = try XCTUnwrap(pixels.bitmapData)
        func opaque(_ x: Int, _ y: Int) -> Bool { data[y * pixels.bytesPerRow + x * 4 + 3] > 170 }
        let top = try XCTUnwrap((0..<height).first { opaque(width / 2, $0) })
        let bottom = try XCTUnwrap((0..<height).last { opaque(width / 2, $0) })
        let middle = min(top + 15, bottom)
        let left = try XCTUnwrap((0..<width).first { opaque($0, middle) })
        let right = try XCTUnwrap((0..<width).last { opaque($0, middle) })
        return .init(
            width: CGFloat(right - left + 1), height: CGFloat(bottom - top + 1), top: CGFloat(top),
            offset: CGFloat(left + right + 1 - width) / 2)
    }

    func assertAnchored(_ outline: Outline, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(outline.top, model.geometry.topInset, accuracy: 1, file: file, line: line)
        XCTAssertEqual(outline.offset, 0, accuracy: 1, file: file, line: line)
        XCTAssertGreaterThanOrEqual(outline.height, model.geometry.height - 1, file: file, line: line)
        XCTAssertGreaterThanOrEqual(outline.width, model.geometry.compactWidth - 2, file: file, line: line)
        XCTAssertEqual(controller.panel.frame.maxY, compactFrame.maxY, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(controller.panel.frame.midX, compactFrame.midX, accuracy: 0.5, file: file, line: line)
    }
}

final class NotchMotionTests: XCTestCase {
    @MainActor func testResizeStartsAtTheMenuBarAndEndsOnTheCompactFrame() async throws {
        for floating in [false, true] {
            let fixture = MotionFixture(floating: floating)
            defer { fixture.close() }
            let model = fixture.model
            fixture.assertAnchored(try fixture.sample())
            var prepared: [PanelMode] = []
            let prepare = model.prepareExpansion
            model.prepareExpansion = { [weak model] in
                prepared.append(model?.mode ?? .notice)
                prepare?()
            }
            model.expand()
            XCTAssertEqual(prepared, [.collapsed])
            for _ in 0..<4 {
                fixture.assertAnchored(try fixture.sample())
                try await Task.sleep(for: .milliseconds(12))
            }
            model.collapse()
            fixture.assertAnchored(try fixture.sample())
            try await Task.sleep(for: .milliseconds(45))
            model.expand(.switcher)
            fixture.assertAnchored(try fixture.sample())
            let generation = model.motionID
            model.motionFinished?(false, generation - 1)
            XCTAssertGreaterThan(fixture.controller.panel.frame.width, fixture.compactFrame.width)
            try await Task.sleep(for: .milliseconds(90))
            fixture.assertAnchored(try fixture.sample())
            model.collapse()
            fixture.assertAnchored(try fixture.sample())
            try await Task.sleep(for: .milliseconds(850))
            XCTAssertEqual(fixture.controller.panel.frame, fixture.compactFrame)
            fixture.assertAnchored(try fixture.sample())
        }
    }

    @MainActor func testInvisibleQuestionCannotBeSubmittedDuringOpen() async throws {
        let f = MotionFixture(count: 0)
        defer { f.close() }
        let m = f.model
        let q = IslandQuestion(
            id: "theme", question: "Which one?", options: [.init("One"), .init("Two")], allowText: false)
        let e = IslandEvent(
            agent: "codex", sessionID: "question", phase: .question, questions: [q], metadata: ["requestID": "q"])
        m.receive(e) { _ in }
        _ = try f.sample()
        m.expand(.attention)
        f.layout()
        let target = KeyTarget.option("q", 0, 0)
        m.registerControls([target])
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertFalse(m.canUse(target))
            XCTAssertFalse(m.handleKey(code: kVK_ANSI_1, flags: m.settings.panelFlags))
            XCTAssertEqual(m.coordinator.awaiting, 1)
        }
        try await Task.sleep(for: .milliseconds(850))
        f.layout()
        XCTAssertTrue(m.canUse(target))
        XCTAssertTrue(m.handleKey(code: kVK_ANSI_1, flags: m.settings.panelFlags))
        XCTAssertEqual(m.coordinator.awaiting, 0)
    }

    @MainActor func testImmediateCloseAndReopenIgnoreThePreviousCompletion() async throws {
        let f = MotionFixture(count: 120)
        defer { f.close() }
        let m = f.model
        m.expand(.switcher)
        f.layout()
        m.collapse()
        let old = m.motionID
        m.expand(.switcher)
        f.layout()
        m.motionFinished?(false, old)
        try await Task.sleep(for: .milliseconds(830))
        XCTAssertEqual(m.mode, .switcher)
        XCTAssertTrue(m.surfaceReady)
        XCTAssertGreaterThan(f.controller.panel.frame.width, f.compactFrame.width)
        f.assertAnchored(try f.sample())
        m.collapse()
        m.motionFinished?(true, m.motionID - 1)
        m.motionFinished?(false, m.motionID)
        XCTAssertEqual(f.controller.panel.frame, f.compactFrame)
    }

    @MainActor func testNonSessionPagesCannotNavigateHiddenRows() async throws {
        let m = IslandModel(preview: true)
        DemoScene.overview.seed(m)
        defer { m.coordinator.finish() }
        for mode in [PanelMode.usage, .notice, .background] {
            m.expand(mode)
            let before = m.selectedID
            for code in [kVK_DownArrow, kVK_UpArrow, m.settings.code(.jump)] {
                XCTAssertFalse(m.handleKey(code: code, flags: m.settings.panelFlags))
            }
            XCTAssertEqual(m.selectedID, before)
            XCTAssertEqual(m.mode, mode)
        }
        let target = try XCTUnwrap(m.visible.last)
        m.select(target.id)
        m.expandedDetail = target.id
        m.expand(.completion)
        XCTAssertFalse(m.handleKey(code: kVK_DownArrow, flags: m.settings.panelFlags))
        XCTAssertEqual(m.current?.id, target.id)
        XCTAssertEqual(m.expandedDetail, target.id)
    }

    @MainActor func testSnapshotBypassesAnimatedHandoff() async throws {
        let f = MotionFixture(animated: false)
        defer { f.close() }
        _ = try f.sample()
        f.model.expand()
        XCTAssertTrue(f.model.surfaceReady)
        let open = try f.sample()
        XCTAssertGreaterThan(open.height, 130)
        f.model.collapse()
        XCTAssertEqual(f.controller.panel.frame, f.compactFrame)
        f.assertAnchored(try f.sample())
    }
}

extension NotchMotionTests {
    func testCompactAndExpandedTextNeverCompeteDuringMorph() {
        typealias Fade = NotchContentTransition
        var old: CGFloat = 0
        for frame in -1...101 {
            let progress = CGFloat(frame) / 100
            let expanded = Fade.opacity(for: .expanded, progress: progress)
            let compact = Fade.opacity(for: .compact, progress: 1 - progress)
            XCTAssertGreaterThanOrEqual(expanded, old)
            XCTAssertLessThan(min(compact, expanded), 0.18)
            XCTAssertGreaterThan(expanded + compact, 0.3, "There must not be a blank frame")
            XCTAssertLessThanOrEqual(expanded + compact, 1.00001)
            old = expanded
        }
        XCTAssertEqual(Fade.opacity(for: .expanded, progress: 1), 1)
        XCTAssertEqual(Fade.opacity(for: .compact, progress: 1), 1)
    }
}
