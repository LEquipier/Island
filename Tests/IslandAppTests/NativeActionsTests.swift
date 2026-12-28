import AppKit
import IslandCore
import IslandUsage
import SwiftUI
import XCTest

@testable import IslandApp

/// Each NSEvent is sent directly to our offscreen test NSPanel. Nothing goes to
/// the system event queue, any visible window, a connected agent or the pointer.
@MainActor private final class TestSurface {
    let model: IslandModel
    let window: NSPanel
    var contentHeight = CGFloat.zero
    init(_ scene: DemoScene) {
        _ = NSApplication.shared
        model = IslandModel(preview: true)
        model.geometry = .init(
            screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32, desiredWidth: 648)
        scene.seed(model)
        let root = NSHostingView(rootView: NotchView(model: model))
        root.sizingOptions = []
        window = NSPanel(
            contentRect: NSRect(x: -10000, y: -10000, width: 680, height: 580),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        model.geometryChanged = { [weak self] value in self?.contentHeight = value }
        window.isReleasedWhenClosed = false
        window.contentView = root
        window.setFrameOrigin(.init(x: -10000, y: -10000))
        window.alphaValue = 0.01
        window.orderBack(nil)
        pump()
    }
    func close() {
        model.coordinator.finish()
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }
    func pump() {
        let deadline = Date().addingTimeInterval(0.17)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        } while Date() < deadline
    }
    func press(_ x: CGFloat, _ y: CGFloat) throws {
        let point = NSPoint(x: x, y: 580 - y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: type == .leftMouseUp ? 2 : 1,
                    clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            window.sendEvent(event)
        }
        pump()
    }
}
final class NativeActionsTests: XCTestCase {
    func testApprovalControlCanBeInvokedInIsolatedView() async throws {
        try await MainActor.run {
            let s = TestSurface(.approval)
            defer { s.close() }
            XCTAssertFalse(s.window.isKeyWindow)
            XCTAssertEqual(s.model.coordinator.awaiting, 1)
            XCTAssertEqual(s.model.visibleActions?.count, 1)
            var decidedID: String?
            let pressedID = s.model.current?.current.requestID
            s.model.onDecision = { event in decidedID = event.requestID }
            try s.press(129, s.contentHeight - 30)
            XCTAssertEqual(s.model.coordinator.awaiting, 0)
            XCTAssertEqual(decidedID, pressedID)
        }
    }
    func testCompactPanelAndHeader() async throws {
        try await MainActor.run {
            let s = TestSurface(.compact)
            defer { s.close() }
            XCTAssertEqual(s.model.mode, .collapsed)
            try s.press(202, 15)
            XCTAssertEqual(s.model.mode, .sessions)
            XCTAssertGreaterThan(s.contentHeight, 100)
            XCTAssertFalse(s.model.muted)
            try s.press(606, 16)
            XCTAssertTrue(s.model.muted)
            var page: SettingsPage?
            s.model.openSettings = { page = $0 }
            try s.press(636, 16)
            XCTAssertEqual(page, .general)
            try s.press(340, 15)
            XCTAssertEqual(s.model.mode, .collapsed)
        }
    }
    func testQuestionAndWizardButtons() async throws {
        try await MainActor.run {
            let s = TestSurface(.multi)
            defer { s.close() }
            XCTAssertEqual(s.model.draft.questions.count, 2)
            try s.press(110, 150)
            try s.press(110, 194)
            XCTAssertEqual(s.model.draft.selected["views"]?.count, 2)
            try s.press(330, s.contentHeight - 30)
            XCTAssertEqual(s.model.draft.index, 1)
            try s.press(134, 154)
            XCTAssertEqual(s.model.coordinator.awaiting, 0)
        }
    }
    func testClickingResultExpandsInsteadOfJumpingAway() async throws {
        try await MainActor.run {
            let s = TestSurface(.completion)
            defer { s.close() }
            s.model.expand(.sessions)
            s.model.expandedDetail = nil
            s.pump()
            let key = s.model.current?.id
            try s.press(123, 84)
            XCTAssertEqual(s.model.expandedDetail, key)
            XCTAssertTrue(s.model.mode.expanded)
            XCTAssertGreaterThan(s.contentHeight, 140)
        }
    }
    func testQuotaPanelHidesScrollbarButScrollsToLastRow() async throws {
        try await MainActor.run {
            let s = TestSurface(.compact)
            defer { s.close() }
            let preview = UsageCenter.preview()
            s.model.dashboard = { AnyView(UsageDashboard(center: preview)) }
            s.model.geometry = .init(screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32,
                desiredWidth: 648, desiredHeight: 240)
            s.model.expand(.usage)
            s.pump()
            @MainActor func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                for child in view.subviews { if let result = find(child) { return result } }
                return nil
            }
            let scroll = try XCTUnwrap(find(try XCTUnwrap(s.window.contentView)))
            XCTAssertFalse(scroll.hasVerticalScroller)
            XCTAssertEqual(scroll.contentView.frame.width, scroll.bounds.width, accuracy: 1)
            let top = scroll.documentVisibleRect.minY
            scroll.contentView.scroll(to: CGPoint(x: 0, y: try XCTUnwrap(scroll.documentView).bounds.height))
            scroll.reflectScrolledClipView(scroll.contentView)
            s.pump()
            XCTAssertGreaterThan(scroll.documentVisibleRect.minY, top + 30)
            XCTAssertFalse(scroll.hasVerticalScroller)
        }
    }
    func testUsageAndBack() async throws {
        try await MainActor.run {
            let s = TestSurface(.overview)
            defer { s.close() }
            try s.press(91, 17)
            XCTAssertEqual(s.model.mode, .usage)
            try s.press(50, 15)
            XCTAssertEqual(s.model.mode, .sessions)
            XCTAssertEqual(s.model.coordinator.awaiting, 1)
        }
    }
}

extension NativeActionsTests {
    func testScrollingExposesOnlyVisibleChoiceShortcuts() async throws {
        try await MainActor.run {
            let surface = TestSurface(.empty)
            defer { surface.close() }
            let m = surface.model
            m.geometry = .init(
                screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32, desiredWidth: 648,
                desiredHeight: 250)
            let q = IslandQuestion(
                id: "pick", question: "Pick an option", options: (1...9).map { .init("Choice \($0)") }, allowText: false
            )
            let event = IslandEvent(
                agent: "codex", sessionID: "list", phase: .question, questions: [q],
                metadata: ["requestID": "test-choices"])
            m.receive(event) { _ in }
            m.expand(.attention)
            surface.pump()
            XCTAssertTrue(m.canUse(.option("test-choices", 0, 0)))
            XCTAssertFalse(m.canUse(.option("test-choices", 0, 8)))
            XCTAssertFalse(m.handleKey(code: 25, flags: .control))
            @MainActor func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                for child in view.subviews { if let result = find(child) { return result } }
                return nil
            }
            let scroll = try XCTUnwrap(find(try XCTUnwrap(surface.window.contentView)))
            XCTAssertFalse(scroll.hasVerticalScroller)
            let full = try XCTUnwrap(scroll.documentView).bounds.height
            XCTAssertGreaterThan(full, scroll.documentVisibleRect.height)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: full - scroll.documentVisibleRect.height))
            scroll.reflectScrolledClipView(scroll.contentView)
            surface.pump()
            XCTAssertFalse(m.canUse(.option("test-choices", 0, 0)))
            XCTAssertTrue(m.canUse(.option("test-choices", 0, 8)))
            XCTAssertFalse(m.handleKey(code: 18, flags: .control), "Hidden first choice must not reply")
            XCTAssertTrue(m.handleKey(code: 25, flags: .control))
            XCTAssertEqual(m.coordinator.awaiting, 0)
        }
    }
    func testFirstLayoutUsesNaturalHeightWithoutShortIntermediateFrame() async {
        await MainActor.run {
            let surface = TestSurface(.compact)
            defer { surface.close() }
            let m = surface.model
            m.geometry = .init(
                screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32, desiredWidth: 648,
                desiredHeight: 250)
            for i in 0..<20 {
                m.receive(.init(agent: "codex", sessionID: "job-\(i)", phase: .working, title: "Project \(i)"))
            }
            var changes = [CGFloat]()
            m.geometryChanged = { changes.append($0) }
            m.expand(.switcher)
            surface.pump()
            XCTAssertGreaterThan(changes.last ?? 0, 200)
            XCTAssertFalse(changes.contains(where: { $0 > 35 && $0 < 160 }))
            let old = m.visible[17].id
            let next = m.visible[18].id
            m.select(old)
            surface.pump()
            let selected = m.current!.event
            m.receive(
                .init(
                    agent: selected.agent, sessionID: selected.sessionID, phase: .ended,
                    timestamp: Date().addingTimeInterval(1)))
            surface.pump()
            XCTAssertEqual(m.selectedID, next)
            XCTAssertEqual(m.scrollID, next)
        }
    }
}

extension NativeActionsTests {
    func testLongSwitcherMovesToTheLastRowAndWrapsWithoutStaleOffsets() async throws {
        try await MainActor.run {
            let surface = TestSurface(.empty)
            defer { surface.close() }
            let m = surface.model
            m.geometry = .init(
                screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32, desiredWidth: 648,
                desiredHeight: 302)
            for i in 0..<120 {
                m.receive(.init(agent: "codex", sessionID: "task-\(i)", phase: .working, title: "Project \(i)"))
            }
            m.expand(.switcher)
            surface.pump()
            @MainActor func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                for child in view.subviews { if let result = find(child) { return result } }
                return nil
            }
            let host = try XCTUnwrap(surface.window.contentView)
            let scroll = try XCTUnwrap(find(host))
            let start = try XCTUnwrap(m.visible.first?.id)
            XCTAssertEqual(m.selectedID, start)
            XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
            m.moveSelection(-1)
            surface.pump()
            let last = try XCTUnwrap(m.current?.event)
            XCTAssertEqual(last.key, m.visible.last?.id)
            XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 3000)
            XCTAssertLessThan(try XCTUnwrap(scroll.documentView).bounds.maxY - scroll.documentVisibleRect.maxY, 120)
            m.receive(.init(agent: last.agent, sessionID: last.sessionID, phase: .ended))
            surface.pump()
            XCTAssertEqual(m.selectedID, m.visible.last?.id)
            m.moveSelection(1)
            surface.pump()
            XCTAssertEqual(m.selectedID, start)
            XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 10)
            m.moveSelection(-1)
            surface.pump()
            m.collapse()
            surface.pump()
            XCTAssertNil(m.scrollID)
            m.expand()
            surface.pump()
            XCTAssertEqual(try XCTUnwrap(find(host)).documentVisibleRect.minY, 0, accuracy: 1)
        }
    }
}

extension NativeActionsTests {
    @MainActor func testArchiveButtonHidesOnlyOnBoardWithoutJumping() async throws {
        let surface = TestSurface(.completion)
        defer { surface.close() }
        let model = surface.model
        model.expand(.sessions)
        model.expandedDetail = nil
        surface.pump()
        let before = try XCTUnwrap(model.current)
        var jumped = false
        model.jumpHandler = { _ in jumped = true }
        try surface.press(632, 55)
        XCTAssertEqual(model.archivedOnBoard, [before.id])
        XCTAssertTrue(model.visible.isEmpty)
        XCTAssertEqual(model.mode, .sessions)
        XCTAssertFalse(jumped)
        XCTAssertEqual(model.coordinator.board.sessions[before.id], before)
        model.restoreOnBoard(before.id)
        XCTAssertEqual(model.visible, [before])
        XCTAssertTrue(model.archivedOnBoard.isEmpty)
    }

    @MainActor func testArchiveCannotResolveOrDismissAPendingDecision() async throws {
        let surface = TestSurface(.approval)
        defer { surface.close() }
        let model = surface.model
        let before = try XCTUnwrap(model.current)
        try surface.press(632, 55)
        model.archiveOnBoard(before.id)
        XCTAssertTrue(model.archivedOnBoard.isEmpty)
        XCTAssertEqual(model.coordinator.awaiting, 1)
        XCTAssertEqual(model.current, before)
    }
}
