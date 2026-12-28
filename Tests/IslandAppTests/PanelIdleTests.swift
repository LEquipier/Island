import AppKit
import XCTest
@testable import IslandApp

final class PanelIdleTests: XCTestCase {
    @MainActor func testIdlePanelWakesOnlyAtItsOwnEdgeAndRespectsLock() async {
        _ = NSApplication.shared
        let model = IslandModel(preview: true)
        model.settings.autoHide = true
        model.settings.hideFullScreen = false
        let controller = PanelController(model, testing: true)
        controller.start()
        defer { controller.stop() }
        let frame = controller.panel.frame
        let edge = CGPoint(x: frame.midX, y: frame.maxY - 1)
        controller.hitTest(.zero)
        model.lastActivity = .distantPast
        controller.maintenance()
        XCTAssertTrue(model.hiddenIdle)
        controller.setFullscreen(true)
        controller.hitTest(edge)
        XCTAssertFalse(model.hover)
        XCTAssertFalse(controller.shown)
        controller.setFullscreen(false)
        controller.setDisplayState(locked: true)
        controller.hitTest(edge)
        XCTAssertFalse(model.hover)
        controller.setDisplayState(locked: false)
        controller.hitTest(.zero)
        model.lastActivity = .distantPast
        controller.maintenance()
        controller.hitTest(edge)
        XCTAssertTrue(model.hover)
        XCTAssertFalse(model.hiddenIdle)
        XCTAssertFalse(controller.panel.ignoresMouseEvents)
    }

    @MainActor func testPointerKeepsCompactPanelAliveUntilThirtySecondsAfterLeaving() async {
        let model = IslandModel(preview: true)
        model.settings.autoHide = true
        model.hoverChanged(true)
        model.lastActivity = .distantPast
        model.tick(.now)
        XCTAssertFalse(model.hiddenIdle)
        model.hoverChanged(false)
        model.tick(Date().addingTimeInterval(29))
        XCTAssertFalse(model.hiddenIdle)
        model.tick(Date().addingTimeInterval(31))
        XCTAssertTrue(model.hiddenIdle)
    }
}
