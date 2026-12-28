import AppKit
import XCTest

@testable import IslandApp

final class FullscreenVisibilityTests: XCTestCase {
    @MainActor func testNativeFullscreenOnCameraDisplay() async {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        func covers(_ y: CGFloat, _ height: CGFloat, width: CGFloat = 1512) -> Bool {
            PanelController.coversDisplay(
                CGRect(x: 0, y: y, width: width, height: height), frame: screen,
                safeTop: 32, menuHeight: 33, nativeFullscreen: false)
        }
        XCTAssertTrue(covers(33, 949))  // Native green-button fullscreen, with menu bar.
        XCTAssertTrue(covers(32, 950))
        XCTAssertTrue(covers(0, 982))   // Edge-to-edge video.
        XCTAssertFalse(covers(33, 884)) // Zoomed window above the Dock.
        XCTAssertFalse(covers(33, 948))
        XCTAssertFalse(covers(33, 949, width: 756))
        XCTAssertFalse(covers(83, 899))
    }

    @MainActor func testSeparateDisplaysAndMenuReservations() async {
        let external = CGRect(x: -1920, y: -98, width: 1920, height: 1080)
        let belowMenu = CGRect(x: -1920, y: -68, width: 1920, height: 1050)
        func covers(_ rect: CGRect, native: Bool) -> Bool {
            PanelController.coversDisplay(rect, frame: external, safeTop: 0, menuHeight: 30, nativeFullscreen: native)
        }
        XCTAssertTrue(covers(external, native: false))
        XCTAssertTrue(covers(belowMenu, native: true))
        XCTAssertFalse(covers(belowMenu, native: false))
        XCTAssertFalse(covers(CGRect(x: 0, y: 33, width: 1512, height: 949), native: true))
        XCTAssertFalse(covers(external.offsetBy(dx: 100, dy: 0), native: true))
    }
}
