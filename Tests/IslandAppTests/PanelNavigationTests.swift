import AppKit
import IslandCore
import XCTest
@testable import IslandApp

final class PanelNavigationTests: XCTestCase {
    @MainActor func testExplicitUsageAndBackgroundRequestsWhileFullscreen() async {
        _ = NSApplication.shared
        let model = IslandModel(preview: true)
        let controller = PanelController(model, testing: true)
        let shortcuts = Shortcuts(model: model, testing: true)
        controller.start()
        defer {
            controller.stop()
            shortcuts.stop()
        }
        shortcuts.panelVisible = { controller.shown }
        var cycles = 0
        model.cycleUsage = { cycles += 1 }
        controller.setFullscreen(false)
        shortcuts.showOrCycleUsage()
        XCTAssertTrue(controller.shown)
        controller.setFullscreen(true)
        XCTAssertFalse(controller.shown, "An existing panel must hide when entering full screen")
        shortcuts.showOrCycleUsage()
        XCTAssertTrue(controller.shown)
        XCTAssertEqual(cycles, 0, "Reopening a hidden panel must not switch accounts")
        controller.setFullscreen(true)
        XCTAssertTrue(controller.shown, "A second placement check must not dismiss a user request")
        shortcuts.showOrCycleUsage()
        XCTAssertEqual(cycles, 1)
        model.expand(.sessions)
        XCTAssertTrue(controller.shown, "Back to sessions should stay visible")
        model.collapse()
        XCTAssertFalse(controller.shown)
        model.expand(.usage)
        controller.setFullscreen(false)
        controller.setFullscreen(true)
        XCTAssertFalse(controller.shown, "Manual reveal must not carry over to the next full-screen session")
        model.collapse()
        model.expand(.background)
        XCTAssertTrue(controller.shown)
        controller.setDisplayState(locked: true)
        XCTAssertFalse(controller.shown)
        controller.setDisplayState(locked: false)
        XCTAssertFalse(controller.shown)
        model.expand(.attention)
        XCTAssertFalse(controller.shown)
        model.collapse()
        controller.setFullscreen(false)
        XCTAssertTrue(controller.shown)
    }

    @MainActor func testLeavingTheSwitcherReleasesOrderWithoutMovingThePointer() async {
        let m = IslandModel(preview: true)
        let a = IslandEvent(agent: "codex", sessionID: "a", phase: .working)
        var b = IslandEvent(agent: "codex", sessionID: "b", phase: .working)
        b.timestamp = a.timestamp.addingTimeInterval(1)
        m.receive(a)
        m.receive(b)
        m.expand(.switcher)
        XCTAssertNotNil(m.heldOrder)
        m.expand(.usage)
        XCTAssertNil(m.heldOrder)
        var newest = a
        newest.timestamp = b.timestamp.addingTimeInterval(1)
        m.receive(newest)
        m.expand(.sessions)
        XCTAssertEqual(m.visible.first?.id, a.key)
        m.hoverChanged(true)
        m.expand(.switcher)
        m.expand(.sessions)
        XCTAssertNotNil(m.heldOrder)
        m.hoverChanged(false)
        XCTAssertNil(m.heldOrder)
    }

    @MainActor func testDisablingGlobalShortcutsClearsTheConflictIndicator() async {
        let m = IslandModel(preview: true)
        let shortcuts = Shortcuts(model: m, testing: true)
        defer { shortcuts.stop() }
        m.shortcutConflict = true
        m.settings.shortcuts = false
        shortcuts.sync()
        XCTAssertFalse(m.shortcutConflict)
    }
}
