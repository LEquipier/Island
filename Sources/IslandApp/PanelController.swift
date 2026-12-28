import AppKit
import IslandCore
import IslandUsage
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
    private var displayFullscreen = false
    private var manualFullscreenPanel = false
    private var spaceSettled: DispatchWorkItem?
    private var sessionLocked = false
    private var screenAsleep = false
    private var locked: Bool { sessionLocked || screenAsleep }
    private static var loginLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
    }
    private let testing: Bool
    private var pendingUpdate: DispatchWorkItem?
    private(set) var shown = false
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
        guard pendingUpdate == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingUpdate = nil
            self?.updatePlacement()
        }
        pendingUpdate = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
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
        pendingUpdate?.cancel()
        pendingUpdate = nil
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
        shown = false
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        panel.contentView = nil
    }
    private typealias WindowInfo = [String: Any]

    private static func bounds(_ window: WindowInfo) -> CGRect? {
        guard let rect = window[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: rect as CFDictionary)
    }

    private func targetDisplay(_ screens: [NSScreen], windows: [WindowInfo], activePID: pid_t?) -> NSScreen? {
        let target = model.settings.screen
        guard target == "focus" else { return screens.first { $0.islandDisplayID == target } ?? screens.first }
        if let activePID, let front = windows.first(where: { $0[kCGWindowOwnerPID as String] as? pid_t == activePID }),
           let bounds = Self.bounds(front) {
            let centre = NSPoint(x: bounds.midX, y: (screens.first?.frame.maxY ?? 0) - bounds.midY)
            if let display = screens.first(where: { $0.frame.contains(centre) }) { return display }
        }
        return screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    func updatePlacement() {
        let s = model.settings
        let screens = NSScreen.screens
        // Resolve focus and full screen from the same WindowServer snapshot.
        let needsWindows = s.hideFullScreen || s.screen == "focus"
        let activePID = needsWindows ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
        let info = needsWindows ? CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [WindowInfo] : nil
        let windows = info?.filter { $0[kCGWindowLayer as String] as? Int == 0 } ?? []
        guard let display = targetDisplay(screens, windows: windows, activePID: activePID) else { return }
        let names = screens.map { ($0.islandDisplayID, $0.localizedName) }
        if model.displayNames.map(\.0) != names.map(\.0) { model.displayNames = names }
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
        setFullscreen(s.hideFullScreen && Self.isFullscreen(display, windows: windows, activePID: activePID))
    }

    func setFullscreen(_ value: Bool) {
        if displayFullscreen != value { manualFullscreenPanel = false }
        displayFullscreen = value
        updateVisibility()
        keys.sync()
        hitTest(NSEvent.mouseLocation)
    }
    private static func isFullscreen(_ display: NSScreen, windows: [WindowInfo], activePID: pid_t?) -> Bool {
        let geometry = FullscreenGeometry(display)
        // A full-screen Space can stay visible on this display while another
        // display has keyboard focus. Only match windows on the panel's screen.
        return windows.contains { item in
            guard let pid = item[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  (item[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0, let rect = bounds(item)
            else { return false }
            return geometry.matches(rect, foreground: pid == activePID)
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
            model.settings.enabled && !locked && (!displayFullscreen || manualFullscreenPanel || model.mode == .switcher)
            && ((model.settings.showIsland && !model.hiddenIdle) || model.mode.expanded)
        if visible != shown {
            shown = visible
            if visible {
                if !testing { panel.orderFrontRegardless() }
            } else {
                panel.ignoresMouseEvents = true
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
        // Only direct navigation may temporarily reveal the panel in full screen.
        // Preserve the user's Back action, but never transfer this to an automatic alert.
        manualFullscreenPanel = displayFullscreen && (
            mode == .usage || mode == .background || mode == .history || mode == .switcher || (mode == .sessions && manualFullscreenPanel)
        )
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
        }
        if mode.expanded { currentHeight = max(currentHeight, model.geometry.height) }
        updateVisibility()
        if mode == .switcher && shown && !testing { panel.makeKey() }
        keys.sync()
        hitTest(NSEvent.mouseLocation)
    }
    private func observe(_ event: NSEvent, local: Bool) {
        if event.type == .flagsChanged {
            if model.mode.expanded { keys.updateModifierHints() }
            return
        }
        guard shown || event.type == .mouseMoved else { return }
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
        let overPanel = hoverBounds.contains(point)
        // An idle panel has no window to receive mouse-enter events. Only the
        // compact hit region can wake it, never a hidden or locked display.
        if !shown && overPanel && !locked && !displayFullscreen && model.settings.enabled
            && model.settings.showIsland && model.hiddenIdle {
            model.lastActivity = Date()
            updateVisibility()
        }
        let inside = shown && overPanel
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        if !inside { disarmed = false }
        guard inside != model.hover else { return }
        model.hoverChanged(inside)
        hoverWork?.cancel()
        if inside && model.settings.expandHover && !disarmed && !model.mode.expanded && !testing {
            let task = DispatchWorkItem { [weak self] in
                guard let self, self.shown, !self.locked, self.model.settings.expandHover,
                    self.model.hover, !self.model.mode.expanded, !self.disarmed else { return }
                self.model.expand()
            }
            hoverWork = task
            DispatchQueue.main.asyncAfter(deadline: .now() + model.settings.hoverDelay, execute: task)
        }
    }
}
