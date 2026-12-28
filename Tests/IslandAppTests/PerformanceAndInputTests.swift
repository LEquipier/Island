import AppKit
import IslandCore
import XCTest

@testable import IslandApp

final class PerformanceAndInputTests: XCTestCase {
    func testCollapsedProjectionIgnoresTranscriptNoise() async {
        await MainActor.run {
            let model = IslandModel(preview: true)
            var event = IslandEvent(agent: "codex", sessionID: "A", phase: .working, title: "first", tool: "Read")
            model.receive(event)
            let state = SurfaceSignature(model)
            for i in 0..<20 {
                event.timestamp = Date()
                event.message = "event \(i)"
                event.command = "file\(i)"
                model.receive(event)
                XCTAssertEqual(SurfaceSignature(model), state)
            }
            event.tool = "Edit"
            model.receive(event)
            XCTAssertNotEqual(SurfaceSignature(model), state)
        }
    }
    func testSpriteFramesAreReusedAcrossSessions() async {
        await MainActor.run {
            let a = PetArtwork.frames(.working)
            let b = PetArtwork.frames(.started)
            XCTAssertGreaterThan(a.count, 1)
            XCTAssertEqual(a.count, b.count)
            XCTAssertTrue(zip(a, b).allSatisfy { $0.0 === $0.1 })
            XCTAssertEqual(PetArtwork.frames(.completed).count, 1)
            XCTAssertEqual(PetArtwork.frames(.idle).count, 1)
        }
    }
    func testPointerLeavesWhileTypingAndSwitchToAnotherPlan() async {
        await MainActor.run {
            let m = IslandModel(preview: true)
            let a = IslandEvent(agent: "claude", sessionID: "a", phase: .plan, metadata: ["requestID": "r1"])
            let b = IslandEvent(agent: "claude", sessionID: "b", phase: .plan, metadata: ["requestID": "r2"])
            m.receive(a) { _ in }
            m.receive(b) { _ in }
            m.expand()
            m.select(a.key)
            m.replyFocus("r1", focused: true)
            m.feedback = "only visible for a"
            m.hoverChanged(true)
            m.hoverChanged(false)
            XCTAssertEqual(m.composingID, "r1")
            m.select(b.key)
            XCTAssertNil(m.composingID)
            XCTAssertTrue(m.feedback.isEmpty)
            m.feedback = "only for b"
            m.select(a.key)
            XCTAssertEqual(m.feedback, "only visible for a")
            m.cancelRequest("r1")
            m.select(b.key)
            XCTAssertEqual(m.feedback, "only for b")
            m.coordinator.finish()
        }
    }
    func testRepeatedResizeKeepsTheNotchAnchorAndReleasesHitArea() async {
        await MainActor.run {
            _ = NSApplication.shared
            let model = IslandModel(preview: true)
            let p = PanelController(model, testing: true)
            p.start()
            defer { p.stop() }
            let small = p.panel.frame
            for _ in 0..<64 {
                model.expand()
                XCTAssertEqual(p.panel.frame.midX, small.midX, accuracy: 1)
                XCTAssertEqual(p.panel.frame.maxY, small.maxY, accuracy: 1)
                model.collapse()
                XCTAssertEqual(p.panel.frame, small)
                p.hitTest(.init(x: small.midX, y: small.maxY - 40))
                XCTAssertTrue(p.panel.ignoresMouseEvents)
            }
        }
    }
}

extension PerformanceAndInputTests {
    func testEditorOwnsUnmodifiedKeysAndRequiresExplicitSubmission() async {
        await MainActor.run {
            let model = IslandModel(preview: true)
            let q = IslandQuestion(
                id: "choice", question: "choose", options: [.init("one"), .init("two")], multiSelect: true)
            let e = IslandEvent(
                agent: "claude", sessionID: "form", phase: .question, questions: [q], metadata: ["requestID": "form1"])
            model.receive(e) { _ in }
            model.receive(.init(agent: "codex", sessionID: "agent", phase: .working))
            model.expand(.switcher)
            model.select(e.key)
            model.replyFocus("form1", focused: true)
            model.draft.text[q.id] = "a typed response"
            for code in [36, 123, 124, 125, 126] {
                XCTAssertFalse(model.handleKey(code: code, flags: []))
            }
            XCTAssertFalse(model.handleKey(code: 45, flags: .control))
            XCTAssertEqual(model.selectedID, e.key)
            XCTAssertTrue(model.mode.expanded)
            XCTAssertEqual(model.coordinator.awaiting, 1)
            XCTAssertTrue(model.handleKey(code: model.settings.code(.submit), flags: model.settings.panelFlags))
            XCTAssertEqual(model.coordinator.awaiting, 0)
        }
    }
    func testNewReplyResetsOnlyTheRightHistoryPosition() async {
        await MainActor.run {
            let m = IslandModel(preview: true)
            @MainActor func finish(_ id: String, _ text: String) {
                m.receive(.init(agent: "codex", sessionID: id, phase: .working, prompt: text))
                m.receive(.init(agent: "codex", sessionID: id, phase: .completed, message: text))
            }
            finish("a", "begin")
            finish("b", "another")
            finish("a", "continue")
            m.pageIndex["codex:a"] = 0
            m.pageIndex["codex:b"] = 0
            finish("a", "final")
            XCTAssertNil(m.pageIndex["codex:a"])
            XCTAssertEqual(m.pageIndex["codex:b"], 0)
            XCTAssertEqual(m.coordinator.board.sessions["codex:a"]?.history.last?.message, "final")
        }
    }
    func testTypingPlanFeedbackCannotTriggerAnApproval() async {
        await MainActor.run {
            let m = IslandModel(preview: true)
            let e = IslandEvent(agent: "claude", sessionID: "plan", phase: .plan, metadata: ["requestID": "plan-42"])
            m.receive(e) { _ in }
            m.expand(.attention)
            m.replyFocus("plan-42", focused: true)
            m.feedback = "revise step two"
            XCTAssertFalse(m.handleKey(code: m.settings.code(.approve), flags: .control))
            XCTAssertEqual(m.coordinator.awaiting, 1)
            XCTAssertTrue(m.handleKey(code: m.settings.code(.submit), flags: .control))
            XCTAssertEqual(m.coordinator.awaiting, 0)
        }
    }
}

extension PerformanceAndInputTests {
    func testFinishingChildNeverBorrowsAnotherSessionsCard() async {
        await MainActor.run {
            let m = IslandModel(preview: true)
            m.snapshot = false
            m.reminder.includeChildren = true
            m.reminder.dwell = 0
            m.receive(.init(agent: "claude", sessionID: "parent", phase: .working))
            m.receive(.init(agent: "codex", sessionID: "unrelated", phase: .working))
            m.receive(
                .init(
                    agent: "claude", sessionID: "child", phase: .completed, message: "Report",
                    metadata: ["parentID": "parent"]))
            XCTAssertEqual(m.mode, .completion)
            XCTAssertEqual(m.rows.map(\.id), ["claude:child"])
            m.receive(.init(agent: "claude", sessionID: "child", phase: .ended))
            XCTAssertEqual(m.mode, .collapsed)
            XCTAssertNil(m.expandedDetail)
            XCTAssertEqual(m.visible.count, 2)
        }
    }
    func testTransitionFromCompletionToInteractiveQuestion() async {
        await MainActor.run {
            let m = IslandModel(preview: true)
            m.snapshot = false
            m.reminder.dwell = 0
            m.receive(.init(agent: "codex", sessionID: "old", phase: .completed, message: "done"))
            XCTAssertEqual(m.mode, .completion)
            let question = IslandQuestion(id: "new form", question: "Run tests?", options: [.init("Yes")])
            m.receive(
                .init(
                    agent: "claude", sessionID: "new", phase: .question, questions: [question],
                    metadata: ["requestID": "answers"])
            ) { _ in }
            XCTAssertEqual(m.currentRequestID, "answers")
            XCTAssertEqual(m.draft.question, question)
            m.choose(0, for: m.current!.current)
            XCTAssertEqual(m.coordinator.awaiting, 0)
        }
    }
    func testClosingEditorAndSessionApprovalConfirmation() async {
        await MainActor.run {
            let m = IslandModel(preview: true)
            m.snapshot = false
            m.receive(.init(agent: "claude", sessionID: "old", phase: .working))
            m.expand()
            var focus = [Bool]()
            m.keyboardFocus = { focus.append($0) }
            m.rename(m.current!)
            m.receive(.init(agent: "claude", sessionID: "old", phase: .ended))
            XCTAssertNil(m.editingName)
            XCTAssertEqual(focus, [true, false])
            m.receive(
                .init(
                    agent: "claude", sessionID: "new", phase: .approval,
                    metadata: ["requestID": "new-id", "allowSession": "true"])
            ) { _ in }
            m.confirmingSession = "new-id"
            XCTAssertFalse(m.handleKey(code: m.settings.code(.deny), flags: .control))
            XCTAssertFalse(m.handleKey(code: m.settings.code(.approve), flags: .control))
            XCTAssertEqual(m.coordinator.awaiting, 1)
            XCTAssertTrue(m.handleKey(code: 53, flags: []))
            XCTAssertNil(m.confirmingSession)
            m.coordinator.finish()
        }
    }
}

extension PerformanceAndInputTests {
    func testScreenWakeBeforeUnlockKeepsPanelHidden() async {
        await MainActor.run {
            _ = NSApplication.shared
            let model = IslandModel(preview: true)
            let panel = PanelController(model, testing: true)
            panel.start()
            defer { panel.stop() }
            model.expand()
            panel.setDisplayState(locked: true)
            panel.setDisplayState(asleep: true)
            panel.setDisplayState(asleep: false)
            model.expand(.attention)
            XCTAssertEqual(model.mode, .collapsed)
            XCTAssertTrue(panel.panel.ignoresMouseEvents)
            panel.setDisplayState(locked: false)
            model.expand()
            XCTAssertTrue(model.mode.expanded)
        }
    }
}

extension PerformanceAndInputTests {
    func testMotionAndSelectionAreIndependentFromDemoPersistence() async throws {
        try await MainActor.run {
            let name = "IslandTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            var labels = SessionLabels()
            labels.names["claude:theme"] = "real title"
            let data = try JSONEncoder().encode(labels)
            defaults.set(data, forKey: "SessionLabels")
            let m = IslandModel(defaults: defaults, preview: true)
            defer { m.coordinator.finish() }
            XCTAssertTrue(m.coordinator.board.labels.names.isEmpty)
            m.settings.enabled = false
            m.settings.nativeClaude = true
            m.settings.codexPolicy = "silent"
            DemoScene.approval.seed(m)
            XCTAssertEqual(m.demoScene, .approval)
            XCTAssertEqual(m.coordinator.awaiting, 1)
            XCTAssertFalse(m.allowsMotion)
            let still = SurfaceSignature(m)
            m.animatesDemo = true
            XCTAssertNotEqual(still, SurfaceSignature(m))
            for scene in DemoScene.allCases {
                scene.seed(m)
                XCTAssertEqual(m.demoScene, scene)
                XCTAssertTrue(m.snapshot)
                XCTAssertTrue(m.allowsMotion)
                XCTAssertNotEqual(m.visible.first?.title, "real title")
            }
            XCTAssertEqual(defaults.data(forKey: "SessionLabels"), data)
            XCTAssertNil(defaults.data(forKey: "IslandPreferences"))
        }
    }

    func testAllSubmitAffordancesShareOneVisibleShortcut() {
        let key = KeyTarget.submit("q", 0)
        let visible = CGRect(x: 2, y: 48, width: 60, height: 20)
        let partial = CGRect(x: 2, y: 73, width: 60, height: 20)
        var bounds: [ActionAnchor: CGRect] = [.viewport: CGRect(x: 0, y: 0, width: 100, height: 80)]
        ActionBounds.reduce(value: &bounds) { [.control(key, inEditor: true): visible] }
        ActionBounds.reduce(value: &bounds) { [.control(key): partial] }
        XCTAssertEqual(ActionBounds.visibleControls(bounds), [key])
        bounds[.control(key, inEditor: true)] = partial
        XCTAssertTrue(ActionBounds.visibleControls(bounds).isEmpty)
        bounds[.control(key)] = visible
        XCTAssertEqual(ActionBounds.visibleControls(bounds), [key])
        bounds[.viewport] = nil
        XCTAssertTrue(ActionBounds.visibleControls(bounds).isEmpty)
    }

    @MainActor func testManualDwellSurvivesPointerExit() async throws {
        let name = "IslandTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let m = IslandModel(defaults: defaults)
        m.reminder.dwell = 0
        m.receive(.init(agent: "codex", sessionID: "one", phase: .completed, message: "ready"))
        XCTAssertEqual(m.mode, .completion)
        m.hoverChanged(true)
        m.hoverChanged(false)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(m.mode, .completion)
        m.collapse()
        XCTAssertEqual(m.mode, .collapsed)
    }
}
