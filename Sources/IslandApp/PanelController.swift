import AppKit
import IslandCore
import SwiftUI

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func cancelOperation(_ sender: Any?) { (contentView as? NotchHosting)?.dismiss?() }
}
private final class NotchHosting: NSHostingView<NotchView> {
    var dismiss: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }
}
extension NSScreen {
    var islandDisplayID: String {
        if let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return number.stringValue
        }
        return localizedName
    }
    var cutout: CGFloat {
        guard let a = auxiliaryTopLeftArea, let b = auxiliaryTopRightArea, safeAreaInsets.top > 0 else { return 0 }
        return max(0, b.minX - a.maxX)
    }
}
@MainActor final class PanelController {
    private let model: IslandModel
    let panel: IslandPanel
    private let keys: Shortcuts
    private var globalEvent: Any?
    private var localEvent: Any?
    private var observations = [(NotificationCenter, NSObjectProtocol)]()
    private var hoverWork: DispatchWorkItem?
    private var currentHeight: CGFloat = 33
    private var settleFallback: DispatchWorkItem?
    private var presented: CGFloat = 0
    private var transitioning = false
    private var expandedFrame = CGRect.zero
    private var compactFrame = CGRect.zero
    private var hoverBounds = CGRect.zero
    private var disarmed = false
    private var screen: NSScreen?
    private var displayFullscreen = false
    private var spaceSettled: DispatchWorkItem?
    private var sessionLocked = false
    private var screenAsleep = false
    private var locked: Bool { sessionLocked || screenAsleep }
    private static var loginLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }
    private let testing: Bool
    private var pendingUpdate = false
    private var shown = false
    init(_ model: IslandModel, testing: Bool = false) {
        self.model = model
        self.testing = testing
        panel = IslandPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered,
            defer: false)
        keys = Shortcuts(model: model, testing: testing)
        panel.title = "Island"
        panel.isOpaque = false
        panel.hasShadow = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.acceptsMouseMovedEvents = true
        panel.ignoresMouseEvents = true
        panel.isExcludedFromWindowsMenu = true
        panel.setAccessibilityLabel(tr("AI 会话面板", "AI sessions"))
        let host = NotchHosting(rootView: NotchView(model: model))
        host.sizingOptions = []
        host.dismiss = { [weak self] in self?.model.collapse() }
        panel.contentView = host
        model.registerControls([])
        keys.panelVisible = { [weak self] in
            guard let self else { return false }
            return self.shown && self.panel.isVisible && self.panel.isOnActiveSpace && !self.locked
        }
        model.keyTargetsChanged = { [weak self] in self?.keys.sync() }
        model.prepareExpansion = { [weak self] in self?.prepareExpansion() }
        model.expansionProgress = { [weak self] v in self?.updateProgress(v) }
        model.motionFinished = { [weak self] open, id in
            guard let self, self.transitioning else { return }
            self.settle(open, id: id)
        }
        model.modeChanged = { [weak self] new in self?.modeChanged(new) }
        model.geometryChanged = { [weak self] h in
            guard let self else { return }
            self.currentHeight = h
            self.updateHitBounds()
            self.hitTest(NSEvent.mouseLocation)
        }
        model.keyboardFocus = { [weak self] flag in
            if flag { self?.panel.makeKey() } else if self?.model.mode != .switcher { self?.panel.resignKey() }
        }
    }
    func start() {
        if !testing {
            sessionLocked = Self.loginLocked
            screenAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
            keys.suspended = locked
            globalEvent = NSEvent.addGlobalMonitorForEvents(matching: [
                .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .flagsChanged,
            ]) { [weak self] event in
                self?.observe(event, local: false)
            }
            localEvent = NSEvent.addLocalMonitorForEvents(matching: [
                .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .flagsChanged,
            ]) { [weak self] event in
                self?.observe(event, local: true)
                return event
            }
            listen(to: NSApplication.didChangeScreenParametersNotification)
            let workspace = NSWorkspace.shared.notificationCenter
            listen(to: NSWorkspace.activeSpaceDidChangeNotification, in: workspace) { [weak self] in
                self?.spaceChanged()
            }
            listen(to: NSWorkspace.didActivateApplicationNotification, in: workspace)
            listen(to: NSWorkspace.didLaunchApplicationNotification, in: workspace)
            listen(to: NSWorkspace.didTerminateApplicationNotification, in: workspace)
            listen(to: NSWorkspace.didWakeNotification, in: workspace)
            listen(to: NSWorkspace.screensDidSleepNotification, in: workspace) { [weak self] in
                self?.setDisplayState(asleep: true)
            }
            listen(to: NSWorkspace.screensDidWakeNotification, in: workspace) { [weak self] in
                self?.setDisplayState(locked: Self.loginLocked, asleep: false)
            }
            listen(to: NSNotification.Name("com.apple.screenIsLocked"), in: DistributedNotificationCenter.default()) {
                [weak self] in self?.setDisplayState(locked: true)
            }
            listen(to: NSNotification.Name("com.apple.screenIsUnlocked"), in: DistributedNotificationCenter.default()) {
                [weak self] in self?.setDisplayState(locked: false, asleep: false)
            }
        }
        updatePlacement()
        keys.sync()
    }
    func setDisplayState(locked newLock: Bool? = nil, asleep: Bool? = nil) {
        if let newLock { sessionLocked = newLock }
        if let asleep { screenAsleep = asleep }
        keys.suspended = locked
        if locked {
            model.clearPendingGlances()
            hoverWork?.cancel()
            if model.mode.expanded { model.collapse() }
        }
        updateVisibility()
        keys.sync()
        if !locked { hitTest(NSEvent.mouseLocation) }
    }
    private func listen(
        to name: Notification.Name, in center: NotificationCenter = .default, handler: (() -> Void)? = nil
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let handler {
                    handler()
                    return
                }
                self?.queuePlacement()
            }
        }
        observations.append((center, token))
    }
    private func queuePlacement() {
        guard !pendingUpdate else { return }
        pendingUpdate = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.pendingUpdate = false
            self?.updatePlacement()
        }
    }
    private func spaceChanged() {
        queuePlacement()
        // WindowServer can still report the outgoing Space during the transition.
        // Reconcile once after it settles, without polling the window list when idle.
        spaceSettled?.cancel()
        guard model.settings.hideFullScreen else { return }
        let work = DispatchWorkItem { [weak self] in self?.updatePlacement() }
        spaceSettled = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
    }
    func stop() {
        spaceSettled?.cancel()
        spaceSettled = nil
        for (center, token) in observations { center.removeObserver(token) }
        observations.removeAll()
        if let globalEvent {
            NSEvent.removeMonitor(globalEvent)
            self.globalEvent = nil
        }
        if let localEvent {
            NSEvent.removeMonitor(localEvent)
            self.localEvent = nil
        }
        keys.stop()
        model.clearPendingGlances()
        hoverWork?.cancel()
        settleFallback?.cancel()
        settleFallback = nil
        model.prepareExpansion = nil
        model.expansionProgress = nil
        model.motionFinished = nil
        model.modeChanged = nil
        model.geometryChanged = nil
        model.keyTargetsChanged = nil
        model.keyboardFocus = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }
    private func targetDisplay() -> NSScreen? {
        let all = NSScreen.screens
        if model.settings.screen == "focus" {
            if let app = NSWorkspace.shared.frontmostApplication,
                let windows = CGWindowListCopyWindowInfo(
                    [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
                let item = windows.first(where: {
                    $0[kCGWindowOwnerPID as String] as? Int == Int(app.processIdentifier)
                        && ($0[kCGWindowLayer as String] as? Int) == 0
                }),
                let bounds = item[kCGWindowBounds as String] as? [String: CGFloat],
                let x = bounds["X"], let y = bounds["Y"], let w = bounds["Width"], let h = bounds["Height"]
            {
                let centre = NSPoint(x: x + w * 0.5, y: (all.first?.frame.maxY ?? 0) - y - h * 0.5)
                if let display = all.first(where: { $0.frame.contains(centre) }) { return display }
            }
            return all.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        }
        return all.first(where: { $0.islandDisplayID == model.settings.screen }) ?? all.first
    }
    func updatePlacement() {
        guard let display = targetDisplay() else { return }
        screen = display
        let names = NSScreen.screens.map { ($0.islandDisplayID, $0.localizedName) }
        if model.displayNames.map(\.0) != names.map(\.0) { model.displayNames = names }
        let s = model.settings
        let floats = display.cutout > 0 && !s.dynamicFusion
        let g = NotchGeometry(
            screenWidth: display.frame.width, screenHeight: display.frame.height,
            physicalWidth: floats ? 0 : display.cutout, physicalHeight: display.safeAreaInsets.top,
            desiredWidth: s.width, desiredHeight: s.height, customWidth: s.customNotchWidth,
            customHeight: s.customNotchHeight, compact: s.compact, showUsage: model.compactHasUsage)
        if model.geometry != g { model.geometry = g }
        let w = g.expandedWidth + 32
        let h = min(display.frame.height, g.maximumHeight + 40)
        let offset: CGFloat = floats ? max(30, display.frame.maxY - display.visibleFrame.maxY) + 4 : 0
        let top = display.frame.maxY - offset
        expandedFrame = CGRect(x: (display.frame.midX - w / 2).rounded(), y: top - h, width: w, height: h)
        // A full-size transparent Metal backing store costs as much as the expanded panel.
        // Leave the original top-centre anchor intact even with an odd pixel width.
        let cw = min(w, ceil((g.compactWidth + 18) * 0.5) * 2)
        let ch = min(h, ceil(g.height + g.topInset + 3))
        compactFrame = CGRect(x: (display.frame.midX - cw / 2).rounded(), y: top - ch, width: cw, height: ch)
        if !model.mode.expanded { currentHeight = g.height }
        if !transitioning { presented = model.mode.expanded ? 1 : 0 }
        resizeWindow(expanded: model.mode.expanded || transitioning)
        updateHitBounds()
        displayFullscreen = s.hideFullScreen && Self.isFullscreen(display)
        updateVisibility()
        keys.sync()
        hitTest(NSEvent.mouseLocation)
    }
    static func coversDisplay(_ window: CGRect, frame: CGRect, safeTop: CGFloat, menuHeight: CGFloat,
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
    static func isFullscreen(_ display: NSScreen) -> Bool {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return false }
        var frame = display.frame
        frame.origin.y = (NSScreen.screens.first?.frame.maxY ?? frame.maxY) - frame.maxY
        let safeTop = display.safeAreaInsets.top
        let menuHeight = display.frame.maxY - display.visibleFrame.maxY
        let native = NSApp.currentSystemPresentationOptions.contains(.fullScreen)
        let activePID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // A full-screen Space can stay visible on this display while another
        // display has keyboard focus. Only match windows on the panel's screen.
        return info.contains { item in
            guard item[kCGWindowLayer as String] as? Int == 0,
                let pid = item[kCGWindowOwnerPID as String] as? Int32, pid != getpid(),
                (item[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
                let rect = item[kCGWindowBounds as String] as? [String: CGFloat],
                let w = rect["Width"], let h = rect["Height"], let x = rect["X"], let y = rect["Y"]
            else { return false }
            return coversDisplay(CGRect(x: x, y: y, width: w, height: h), frame: frame, safeTop: safeTop,
                                 menuHeight: menuHeight, nativeFullscreen: native && pid == activePID)
        }
    }
    func activityChanged() {
        updateVisibility()
        if model.mode.expanded { keys.sync() }
    }
    func maintenance() {
        if locked && !testing {
            // The process might have been launched after a lock notification.
            // Reconcile a missed unlock without querying WindowServer on every move.
            let asleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
            if !asleep && !Self.loginLocked { setDisplayState(locked: false, asleep: false) }
        }
        updateVisibility()
        if model.shortcutConflict { keys.sync() }
    }
    private func resizeWindow(expanded: Bool) {
        let frame = expanded ? expandedFrame : compactFrame
        if !frame.isEmpty && panel.frame != frame { panel.setFrame(frame, display: false) }
    }
    private func updateHitBounds() {
        let g = model.geometry
        let expanded = model.mode.expanded
        let fraction = expanded ? presented : 0
        let width = g.compactWidth + (model.visibleIslandWidth - g.compactWidth) * fraction
        let height = g.height + max(0, currentHeight - g.height) * fraction
        let frame = panel.frame
        hoverBounds = CGRect(
            x: frame.midX - width / 2, y: frame.maxY - height - g.topInset, width: width,
            height: height + g.topInset + 0.5)
    }
    private func updateVisibility() {
        let visible =
            model.settings.enabled && !locked && (!displayFullscreen || model.mode == .switcher)
            && ((model.settings.showIsland && !model.hiddenIdle) || model.mode.expanded)
        if visible != shown {
            shown = visible
            if visible {
                if !testing { panel.orderFrontRegardless() }
            } else {
                panel.orderOut(nil)
                model.hoverChanged(false)
                hoverWork?.cancel()
            }
        }
    }
    private var shouldAnimate: Bool {
        model.allowsMotion && !locked && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
    private func prepareExpansion() {
        guard !locked else { return }
        settleFallback?.cancel()
        settleFallback = nil
        transitioning = shouldAnimate
        if !transitioning { presented = 1 }
        model.surfaceReady = !transitioning
        // AppKit must complete this layout while SwiftUI is still displaying
        // the compact island. Otherwise it interpolates from the old window's
        // centre and detaches the first frame from the menu bar.
        if panel.frame != expandedFrame {
            resizeWindow(expanded: true)
            panel.contentView?.layoutSubtreeIfNeeded()
        }
    }
    private func updateProgress(_ value: CGFloat) {
        guard transitioning else { return }
        presented = min(1, max(0, value))
        guard model.mode.expanded else { return }
        updateHitBounds()
        if !model.surfaceReady, presented >= 0.985 { model.surfaceReady = true }
        if !testing { hitTest(NSEvent.mouseLocation) }
    }
    private func settle(_ expanded: Bool, id: UInt64) {
        guard model.motionID == id, model.mode.expanded == expanded, panel.contentView != nil else { return }
        settleFallback?.cancel()
        settleFallback = nil
        transitioning = false
        presented = expanded ? 1 : 0
        model.surfaceReady = true
        if !expanded && panel.frame != compactFrame {
            resizeWindow(expanded: false)
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        updateHitBounds()
        if !testing { hitTest(NSEvent.mouseLocation) }
    }
    private func modeChanged(_ mode: PanelMode) {
        hoverWork?.cancel()
        if locked && mode.expanded {
            model.collapse()
            return
        }
        if !mode.expanded { transitioning = shouldAnimate && panel.frame != compactFrame }
        if transitioning {
            // The final presented frame normally completes the hand-off.
            // A hidden window or a coalesced open-close may skip that transaction.
            settleFallback?.cancel()
            let id = model.motionID
            let fallback = DispatchWorkItem { [weak self] in self?.settle(mode.expanded, id: id) }
            settleFallback = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: fallback)
        } else {
            settle(mode.expanded, id: model.motionID)
        }
        updateHitBounds()
        if mode == .collapsed {
            if model.hover { disarmed = true }
            model.registerControls([])
            currentHeight = model.geometry.height
            panel.resignKey()
        } else if mode == .switcher && !testing {
            panel.makeKey()
        }
        if mode.expanded { currentHeight = max(currentHeight, model.geometry.height) }
        updateVisibility()
        keys.sync()
        hitTest(NSEvent.mouseLocation)
    }
    private func observe(_ event: NSEvent, local: Bool) {
        if event.type == .flagsChanged {
            if model.mode.expanded { keys.updateModifierHints() }
            return
        }
        guard shown else { return }
        let point = event.cgEvent?.unflippedLocation ?? NSEvent.mouseLocation
        if event.type == .mouseMoved && !model.hover && !hoverBounds.contains(point) { return }
        hitTest(point)
        if [.leftMouseDown, .otherMouseDown, .rightMouseDown].contains(event.type) {
            if !model.hover && model.mode.expanded && !model.pinsPanel {
                if !model.mode.automated || model.reminder.dismissOutside {
                    model.collapse()
                }
            } else if model.hover && event.type == .leftMouseDown && !model.mode.expanded && !local
                && model.settings.directTaps
            {
                model.expand()
            }
        }
    }
    func hitTest(_ point: NSPoint) {
        let inside = shown && hoverBounds.contains(point)
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        if !inside { disarmed = false }
        guard inside != model.hover else { return }
        model.hoverChanged(inside)
        hoverWork?.cancel()
        if inside && model.settings.expandHover && !disarmed && !model.mode.expanded && !testing {
            let task = DispatchWorkItem { [weak self] in
                guard let self, self.model.hover, !self.model.mode.expanded && !self.disarmed else { return }
                self.model.expand()
            }
            hoverWork = task
            DispatchQueue.main.asyncAfter(deadline: .now() + model.settings.hoverDelay, execute: task)
        }
    }
}
