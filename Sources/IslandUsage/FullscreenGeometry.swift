import AppKit

/// Panels check their own display. Notification suppression checks the active
/// application's window across displays, using the same screen coordinates.
package struct FullscreenGeometry {
    private let frame: CGRect
    private let safeTop: CGFloat
    private let menuHeight: CGFloat
    private let native: Bool

    @MainActor package init(_ display: NSScreen) {
        var bounds = display.frame
        bounds.origin.y = (NSScreen.screens.first?.frame.maxY ?? bounds.maxY) - bounds.maxY
        frame = bounds
        safeTop = display.safeAreaInsets.top
        menuHeight = display.frame.maxY - display.visibleFrame.maxY
        native = NSApp?.currentSystemPresentationOptions.contains(.fullScreen) == true
    }

    package func matches(_ window: CGRect, foreground: Bool) -> Bool {
        Self.coversDisplay(window, frame: frame, safeTop: safeTop, menuHeight: menuHeight,
                           nativeFullscreen: foreground && native)
    }

    package static func coversDisplay(_ window: CGRect, frame: CGRect, safeTop: CGFloat, menuHeight: CGFloat,
                                      nativeFullscreen: Bool) -> Bool {
        // Both rectangles use WindowServer coordinates (origin at the top left).
        guard abs(window.minX - frame.minX) < 2, abs(window.maxX - frame.maxX) < 2,
              abs(window.maxY - frame.maxY) < 2 else { return false }
        let gap = window.minY - frame.minY
        if abs(gap) < 2 { return true }
        // Native full screen can leave the camera strip exposed. The menu bar
        // boundary can be one point below the physical safe area.
        if safeTop > 0, abs(gap - safeTop) < 2, window.maxY >= frame.maxY { return true }
        return nativeFullscreen && menuHeight > 0 && abs(gap - menuHeight) < 2
    }
}
