import Carbon.HIToolbox
import IslandCore
import SwiftUI
import XCTest

@testable import IslandApp

final class GlanceAndInputTests: XCTestCase {
    @MainActor func testGlanceUsesNotchWingsWithoutOpeningTheList() async {
        let m = IslandModel(preview: true)
        for scenario in [DemoScene.quotaWarning, .cardArrival, .cardExpiry] {
            scenario.seed(m)
            XCTAssertEqual(m.mode, .notice)
            XCTAssertNotNil(m.currentGlance)
            XCTAssertGreaterThan(m.visibleIslandWidth, m.geometry.compactWidth)
            XCTAssertLessThan(m.visibleIslandWidth, m.geometry.expandedWidth)
            XCTAssertGreaterThanOrEqual((m.visibleIslandWidth - m.geometry.cutoutWidth) / 2, 110)
            m.expand(.usage)
            XCTAssertNil(m.currentGlance)
            XCTAssertEqual(m.visibleIslandWidth, m.geometry.expandedWidth)
            m.collapse()
            XCTAssertNil(m.notice)
            XCTAssertEqual(m.visibleIslandWidth, m.geometry.compactWidth)
        }
    }
    @MainActor func testGlanceWaitsForTheActiveRequestAndDropsStaleAlerts() async {
        let m = IslandModel(preview: true)
        let now = Date()
        let a = UsageGlance(kind: .warning, provider: "Test", window: "5h", value: 80)
        let b = UsageGlance(kind: .cardsExpiring, provider: "Test", date: now.addingTimeInterval(1))
        let event = IslandEvent(agent: "codex", sessionID: "task", phase: .plan, metadata: ["requestID": "a"])
        m.receive(event) { _ in }
        m.expand(.attention)
        m.feedback = "unfinished"
        m.showGlance(a, now: now)
        m.showGlance(a, now: now)
        m.showGlance(b, now: now)
        XCTAssertEqual(m.mode, .attention)
        XCTAssertEqual(m.feedback, "unfinished")
        m.collapse()
        m.deliverPendingGlance(now: now)
        XCTAssertNil(m.currentGlance)
        m.cancelRequest("a")
        m.receive(.init(agent: "codex", sessionID: "task", phase: .ended))
        m.deliverPendingGlance(now: now.addingTimeInterval(2))
        XCTAssertEqual(m.currentGlance?.id, a.id)
        m.collapse()
        m.deliverPendingGlance(now: now.addingTimeInterval(3))
        XCTAssertNil(m.currentGlance)
        m.expand(.switcher)
        m.showGlance(a, now: now)
        m.collapse()
        m.deliverPendingGlance(now: now.addingTimeInterval(95))
        XCTAssertNil(m.currentGlance)
        m.clearPendingGlances()
    }
    @MainActor func testManualGlanceRemainsOpenUntilDismissed() async throws {
        let m = IslandModel(preview: true)
        m.snapshot = false
        m.reminder.dwell = 0
        m.showGlance(.init(kind: .restored, provider: "Test"))
        m.hoverChanged(true)
        m.hoverChanged(false)
        try await Task.sleep(for: .milliseconds(930))
        XCTAssertEqual(m.mode, .notice)
        m.collapse()
        XCTAssertEqual(m.mode, .collapsed)
    }
    func testQuotaLimitsAndExpiryLabels() {
        let now = Date()
        let item = UsageGlance(kind: .warning, provider: "Test", value: 300)
        XCTAssertEqual(item.value, 100)
        XCTAssertNil(UsageGlance(kind: .warning, provider: "Test", value: .nan).value)
        let end = UsageGlance(kind: .cardsExpiring, provider: "Test", cardCount: 2, date: now.addingTimeInterval(125))
        XCTAssertTrue(end.detail(at: now).contains("3m"))
        XCTAssertTrue(end.detail(at: now.addingTimeInterval(90)).contains("1m"))
        XCTAssertNotEqual(end.detail(at: now.addingTimeInterval(126)), end.detail(at: now))
    }
    @MainActor func testReverseSwitcherIsScopedToTheSwitcherAndRespectsTheRecordedModifier() async {
        let m = IslandModel(preview: true)
        DemoScene.switcher.seed(m)
        let first = m.selectedID
        XCTAssertTrue(m.handleKey(code: kVK_ANSI_Grave, flags: m.settings.switchKey.flags))
        XCTAssertEqual(m.selectedID, m.visible.last?.id)
        XCTAssertTrue(m.handleKey(code: kVK_DownArrow, flags: []))
        XCTAssertEqual(m.selectedID, first)
        XCTAssertTrue(m.handleKey(code: Int(m.settings.switchKey.key), flags: m.settings.switchKey.flags.union(.shift)))
        XCTAssertEqual(m.selectedID, m.visible.last?.id)
        m.settings.reverseSwitcher = false
        XCTAssertFalse(m.handleKey(code: kVK_ANSI_Grave, flags: m.settings.switchKey.flags))
        m.settings.reverseSwitcher = true
        m.expand()
        XCTAssertFalse(m.handleKey(code: kVK_ANSI_Grave, flags: m.settings.switchKey.flags))
    }
    @MainActor func testFaintSignalIgnoresStartupMutedAndDuplicatedEvents() async {
        let suite = "IslandTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let m = IslandModel(defaults: defaults)
        m.reminder.completion = false
        m.onNotification = { _, _ in false }
        m.receive(
            .init(
                agent: "codex", sessionID: "old", phase: .completed, message: "history", metadata: ["initial": "true"]))
        XCTAssertEqual(m.compactSignal.sequence, 0)
        let event = IslandEvent(agent: "codex", sessionID: "new", phase: .completed, message: "ready")
        m.receive(event)
        m.receive(event)
        XCTAssertEqual(m.mode, .collapsed)
        XCTAssertEqual(m.compactSignal.sequence, 1)
        m.quiet = true
        m.receive(.init(agent: "codex", sessionID: "muted", phase: .failed, message: "error"))
        XCTAssertEqual(m.compactSignal.sequence, 1)
    }
    @MainActor func testCompactStatusIsPartOfTheFoldedViewSignature() async {
        let m = IslandModel(preview: true)
        var e = IslandEvent(
            agent: "codex", sessionID: "a", phase: .working, tool: "Compact", metadata: ["compact": "start"])
        m.receive(e)
        let first = SurfaceSignature(m)
        e.timestamp.addTimeInterval(1)
        e.metadata["compact"] = "end"
        m.receive(e)
        XCTAssertNotEqual(first, SurfaceSignature(m))
        e.timestamp.addTimeInterval(1)
        e.metadata = [:]
        e.tool = "Read"
        m.receive(e)
        XCTAssertNil(m.current?.current.metadata["compact"])
        XCTAssertNil(m.current?.current.compactStatus)
    }
    @MainActor func testOnlyAnExplicitLocalWebConfirmationCanContinue() async throws {
        let m = IslandModel(preview: true)
        let web = IslandEvent(
            agent: "codex", sessionID: "a", phase: .approval, tool: "MCP",
            metadata: ["requestID": "r", "source": "followup", "webElicitation": "true", "followUp": "true"])
        m.receive(web) { _ in }
        let normal = IslandEvent(
            agent: "codex", sessionID: "a", phase: .approval, tool: "Bash", metadata: ["requestID": "n"])
        m.receive(normal) { _ in }
        defer { m.coordinator.finish() }
        m.expand(.attention)
        let item = try XCTUnwrap(m.current?.current)
        XCTAssertEqual(m.coordinator.awaiting, 2)
        m.registerControls([.decision("r")])
        XCTAssertFalse(m.handleKey(code: m.settings.code(.approve), flags: m.settings.panelFlags))
        XCTAssertFalse(m.answerReviewed(m.current!.pending, .allow))
        XCTAssertFalse(m.answer(item, .init(.allow)))
        XCTAssertFalse(m.openWebRequest(item))
        var opened = false
        m.webInfo = { _ in .init(service: "Sample", host: "example.invalid", opened: opened) }
        m.openWeb = { _ in
            opened = true
            return true
        }
        m.webConfirmation = { _ in .init(.allow, text: "single-use-proof") }
        XCTAssertFalse(m.finishWebRequest(item))
        XCTAssertTrue(m.openWebRequest(item))
        XCTAssertFalse(m.openWebRequest(item))
        XCTAssertFalse(m.pinsPanel)
        XCTAssertTrue(m.finishWebRequest(item))
        XCTAssertFalse(m.finishWebRequest(item))
        XCTAssertEqual(m.coordinator.awaiting, 1)
        XCTAssertEqual(m.current?.current.requestID, "n")
        XCTAssertFalse(m.current?.current.isWebRequest ?? true)
    }
}

extension GlanceAndInputTests {
    @MainActor func testExplicitTaskListIsIndependentFromInlineDisplay() async {
        let m = IslandModel(preview: true)
        let event = IslandEvent(agent: "codex", sessionID: "one", phase: .working, cwd: "/Projects/Synthetic")
        m.receive(event)
        m.taskObserver = { _ in AnyView(EmptyView()) }
        m.settings.showBackground = false
        m.expand()
        XCTAssertTrue(m.taskScope.isEmpty)
        m.expand(.background)
        XCTAssertEqual(m.taskScope.map(\.key), [event.key])
        m.expand()
        XCTAssertTrue(m.taskScope.isEmpty)
        m.settings.showBackground = true
        XCTAssertEqual(m.taskScope.map(\.key), [event.key])
        m.collapse()
        XCTAssertTrue(m.taskScope.isEmpty)
        DemoScene.overview.seed(m)
        m.expand(.background)
        XCTAssertTrue(m.taskScope.isEmpty)
        m.coordinator.finish()
    }

    @MainActor func testPreviewReplaysAcrossTwoFramesAndDropsLateCompletions() async {
        let m = IslandModel(preview: true)
        m.animatesDemo = true
        DemoScene.approval.seed(m)
        let original = m.current?.current.requestID
        m.replayDemo(reduceMotion: false)
        XCTAssertEqual(m.mode, .collapsed)
        let id = m.motionID
        m.finishSurfaceMotion(expanded: false, generation: id)
        XCTAssertEqual(m.mode, .sessions)
        XCTAssertEqual(m.coordinator.awaiting, 1)
        XCTAssertNotEqual(m.current?.current.requestID, original)
        m.replayDemo(reduceMotion: false)
        let stale = m.motionID
        DemoScene.compact.seed(m)
        m.finishSurfaceMotion(expanded: false, generation: stale)
        XCTAssertEqual(m.demoScene, .compact)
        XCTAssertFalse(m.mode.expanded)
        m.replayDemo(reduceMotion: false)
        XCTAssertTrue(m.mode.expanded)
        m.finishSurfaceMotion(expanded: true, generation: m.motionID)
        XCTAssertFalse(m.mode.expanded)
        DemoScene.multi.seed(m)
        m.replayDemo(reduceMotion: true)
        XCTAssertEqual(m.demoScene, .multi)
        XCTAssertTrue(m.mode.expanded)
        XCTAssertNil(m.pendingReplay)
        m.coordinator.finish()
    }

    @MainActor func testDemoMirrorsCompactUsageDimensionsWithoutChangingLiveSettings() async {
        let live = IslandModel(preview: true)
        let preview = IslandModel(preview: true)
        live.settings.compact = true
        live.settings.glass = true
        live.settings.width = 970
        live.settings.height = 1050
        live.settings.customNotchWidth = 246
        live.displayUsage.showCollapsed = true
        let before = live.settings
        preview.configureDemo(from: live)
        XCTAssertTrue(preview.settings.compact)
        XCTAssertTrue(preview.settings.glass)
        XCTAssertTrue(preview.compactHasUsage)
        XCTAssertEqual(preview.geometry.cutoutWidth, 246)
        XCTAssertLessThanOrEqual(preview.geometry.maximumHeight, 490)
        XCTAssertLessThanOrEqual(preview.geometry.expandedWidth + 32, 728)
        XCTAssertEqual(live.settings, before)
        live.displayUsage.showCollapsed = false
        preview.configureDemo(from: live)
        XCTAssertFalse(preview.compactHasUsage)
        XCTAssertEqual(preview.geometry.compactWidth, 246 + 78)
    }
}
