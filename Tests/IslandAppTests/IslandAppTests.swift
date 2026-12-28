import Carbon.HIToolbox
import IslandCore
import IslandIntegrations
import IslandMonitor
import IslandUsage
import SwiftUI
import XCTest

@testable import IslandApp

private final class Received: @unchecked Sendable {
    private var all: [IslandReply] = []
    private let lock = NSLock()
    var values: [IslandReply] { lock.withLock { all } }
    func push(_ item: IslandReply) { lock.withLock { all.append(item) } }
}

final class IslandAppTests: XCTestCase {
    @MainActor private func preview() -> IslandModel {
        let defaults = UserDefaults(suiteName: "IslandTests.\(UUID().uuidString)")!
        let app = IslandModel(defaults: defaults, preview: true)
        app.settings.silence = []
        return app
    }
    func testSwitcherKeepsStableOrderAndJumpsToChosenItem() async {
        await MainActor.run {
            let m = preview()
            let a = IslandEvent(agent: "codex", sessionID: "a", phase: .working)
            let b = IslandEvent(agent: "claude", sessionID: "b", phase: .working)
            m.receive(a)
            m.receive(b)
            m.expand(.switcher)
            let first = m.visible.first!.id
            var active = a
            active.timestamp = Date().addingTimeInterval(5)
            m.receive(active)
            XCTAssertEqual(m.visible.first?.id, first)
            XCTAssertTrue(m.handleKey(code: kVK_ANSI_N, flags: .control))
            var jumped: String?
            m.jumpHandler = { jumped = $0.key }
            XCTAssertEqual(m.current?.id, m.visible.last?.id)
            XCTAssertTrue(m.handleKey(code: kVK_Return, flags: []))
            XCTAssertEqual(jumped, a.key)
            XCTAssertFalse(m.mode.expanded)
        }
    }
    func testShortcutsAndReplyIsolation() async {
        await MainActor.run {
            let m = preview()
            let received = Received()
            let first = IslandEvent(
                agent: "claude", sessionID: "one", phase: .approval, tool: "Read", command: "README.md")
            var second = first
            second.command = "Other"
            m.receive(first) { received.push($0) }
            let saved = m.current!.current
            m.receive(second) { received.push($0) }
            m.expand(.attention)
            XCTAssertFalse(m.handleKey(code: kVK_ANSI_Y, flags: .command))
            XCTAssertTrue(m.handleKey(code: kVK_ANSI_N, flags: .control))
            XCTAssertFalse(m.answer(saved, .init(.allow)))
            XCTAssertFalse(m.handleKey(code: kVK_ANSI_N, flags: .control, repeated: true))
            XCTAssertEqual(m.current?.current.command, "Other")
            XCTAssertEqual(received.values, [.init(.deny)])
            XCTAssertTrue(m.answer(m.current!.current, .init(.allow)))
            XCTAssertEqual(received.values, [.init(.deny), .init(.allow)])
            XCTAssertEqual(m.coordinator.awaiting, 0)
        }
    }
    func testReadonlyRequestsNeverApprove() async {
        await MainActor.run {
            let m = preview()
            let incoming = IslandEvent(
                agent: "codex", sessionID: "one", phase: .approval,
                metadata: ["requestID": "stale", "jumpOnly": "true"])
            m.receive(incoming)
            m.expand()
            XCTAssertNil(m.current?.current.requestID)
            XCTAssertFalse(m.handleKey(code: kVK_ANSI_Y, flags: .control))
            XCTAssertFalse(m.answer(incoming, .init(.allow)))
        }
    }
    func testCompletedUnreadAndHistory() async {
        await MainActor.run {
            let m = preview()
            let a = IslandEvent(
                agent: "claude", sessionID: "a", phase: .completed, cwd: "/tmp/test", prompt: "Do it", message: "Done",
                metadata: ["initial": "true"])
            m.receive(a)
            XCTAssertEqual(m.mode, .collapsed)
            XCTAssertEqual(m.unread, 0)
            m.receive(IslandEvent(agent: "claude", sessionID: "a", phase: .working))
            m.receive(IslandEvent(agent: "claude", sessionID: "a", phase: .completed, message: "Second"))
            XCTAssertEqual(m.unread, 1)
            XCTAssertEqual(m.current?.history.count, 2)
            m.inspect(m.current!)
            XCTAssertEqual(m.unread, 0)
            XCTAssertEqual(m.expandedDetail, a.key)
        }
    }
    func testHookPrecedenceAndCustomSilence() async {
        await MainActor.run {
            let m = preview()
            let received = Received()
            m.settings.hostedApps["test.app"] = .native
            let e = IslandEvent(
                agent: "codex", sessionID: "id", phase: .approval, cwd: "/tmp/Project",
                metadata: ["hostBundleID": "test.app"])
            m.receive(e) { received.push($0) }
            XCTAssertEqual(received.values, [.init(.passthrough)])
            XCTAssertNil(m.current?.current.requestID)
            XCTAssertTrue(m.visible.count == 1)
            m.filter(m.visible[0], field: .cwd)
            XCTAssertTrue(m.visible.isEmpty)
            m.settings.filters.removeAll()
            XCTAssertEqual(m.visible.count, 1)
        }
    }
    func testDemoNeverLeaksIntoRealDefaults() async {
        await MainActor.run {
            for scene in DemoScene.allCases {
                let m = preview()
                scene.seed(m)
                XCTAssertTrue(m.isDemo)
                XCTAssertNil(m.defaults.data(forKey: "IslandPreferences"))
                XCTAssertNil(m.defaults.data(forKey: "SessionLabels"))
                m.coordinator.finish()
            }
        }
    }
    func testPreferencesRoundtripAndLegacyFields() {
        let suite = "IslandTests.\(UUID().uuidString)"
        let settings = UserDefaults(suiteName: suite)!
        defer { settings.removePersistentDomain(forName: suite) }
        settings.set(Data(#"{"width":830,"cleanupHours":2,"legacy":"preserve"}"#.utf8), forKey: "IslandPreferences")
        var config = IslandSettings.load(from: settings)
        XCTAssertEqual(config.width, 830)
        config.hoverDelay = 0.35
        config.save(in: settings)
        XCTAssertEqual(IslandSettings.load(from: settings), config)
    }
    func testPanelHitRegionWithoutWindowFocus() async {
        await MainActor.run {
            _ = NSApplication.shared
            let m = preview()
            let c = PanelController(m, testing: true)
            c.start()
            defer { c.stop() }
            let f = c.panel.frame
            XCTAssertLessThan(f.width, m.settings.width)
            XCTAssertLessThan(f.height, 65)
            let anchor = f.maxY
            m.expand()
            XCTAssertEqual(c.panel.frame.width, m.settings.width + 32)
            XCTAssertEqual(c.panel.frame.maxY, anchor)
            m.collapse()
            XCTAssertEqual(c.panel.frame, f)
            c.hitTest(.init(x: f.midX, y: f.maxY - 8))
            XCTAssertTrue(m.hover)
            XCTAssertFalse(c.panel.ignoresMouseEvents)
            c.hitTest(.init(x: f.minX + 2, y: f.maxY - 220))
            XCTAssertFalse(m.hover)
            XCTAssertTrue(c.panel.ignoresMouseEvents)
            XCTAssertFalse(c.panel.isKeyWindow)
            XCTAssertFalse(c.panel.isVisible)
        }
    }

    private func roundTrip(
        payload: String, source: String = "claude", command: @escaping @MainActor (IslandModel, IslandEvent) -> Void
    ) async throws -> String {
        let fm = FileManager.default
        let temp = URL(fileURLWithPath: "/tmp").appendingPathComponent("island-\(UUID().uuidString)")
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        let server = IslandBridge(home: temp, root: temp)
        let m = await MainActor.run { preview() }
        try server.start(onEvent: { event, respond in
            Task { @MainActor in
                m.receive(event, reply: respond)
                m.expand(.sessions)
                if let current = m.current?.current { command(m, current) }
            }
        })
        defer { server.stop() }
        let output = await Task.detached {
            IslandCommand.run(
                arguments: ["--source", source, "--timeout", "4"], stdin: Data(payload.utf8), home: temp, root: temp,
                environment: [:])
        }.value
        XCTAssertEqual(output.status, 0)
        let total = await MainActor.run { m.coordinator.awaiting }
        XCTAssertEqual(total, 0)
        return output.output
    }
    func testSocketToPanelApprovalAndRejection() async throws {
        let raw =
            #"{"hook_event_name":"PermissionRequest","session_id":"one","tool_name":"Bash","tool_input":{"command":"echo macOS"}}"#
        for allow in [true, false] {
            let text = try await roundTrip(payload: raw) { model, event in
                XCTAssertEqual(event.command, "echo macOS")
                XCTAssertTrue(model.handleKey(code: allow ? kVK_ANSI_Y : kVK_ANSI_N, flags: .control))
            }
            XCTAssertTrue(text.contains(allow ? #""behavior":"allow""# : #""behavior":"deny""#), text)
        }
    }
    func testSocketToPanelWizardWithFreeText() async throws {
        let raw =
            #"{"hook_event_name":"PreToolUse","session_id":"two","tool_name":"AskUserQuestion","tool_input":{"questions":[{"header":"Targets","question":"Where?","multiSelect":true,"options":[{"label":"QA"},{"label":"Local"}]},{"question":"Comment?","options":[{"label":"Yes"}]}]}}"#
        let text = try await roundTrip(payload: raw) { m, e in
            XCTAssertEqual(m.draft.questions.count, 2)
            m.choose(0, for: e)
            m.choose(1, for: e)
            m.submit(for: e)
            if let id = m.draft.question?.id { m.draft.text[id] = "Ship on Friday" }
            m.submit(for: e)
        }
        XCTAssertTrue(text.contains("QA, Local"), text)
        XCTAssertTrue(text.contains("Ship on Friday"), text)
    }
    func testSocketToPanelPlan() async throws {
        let raw =
            #"{"hook_event_name":"PreToolUse","session_id":"three","tool_name":"ExitPlanMode","tool_input":{"plan":"Rollout\nUpdate migration."}}"#
        let text = try await roundTrip(payload: raw) { m, e in
            XCTAssertEqual(e.phase, .plan)
            XCTAssertTrue(m.answer(e, .init(.feedback, text: "Add a rollback step.")))
        }
        XCTAssertTrue(text.contains("Add a rollback step."), text)
        XCTAssertTrue(text.contains("deny"))
    }
}

extension IslandAppTests {
    func testPendingFocusInvalidation() async {
        await MainActor.run {
            let flow = PendingDecisions()
            let first = IslandEvent(agent: "claude", sessionID: "a", phase: .approval, metadata: ["requestID": "x"])
            let b = IslandEvent(agent: "claude", sessionID: "b", phase: .approval, metadata: ["requestID": "y"])
            let got = Received()
            let aTicket = flow.begin(first) { got.push($0) }
            let bTicket = flow.begin(b) { got.push($0) }
            flow.invalidate(for: .init(agent: "claude", sessionID: "a", phase: .ended))
            XCTAssertFalse(flow.claim(aTicket))
            XCTAssertTrue(flow.claim(bTicket))
            XCTAssertEqual(got.values, [.init(.passthrough)])
            XCTAssertEqual(flow.count, 0)
        }
    }
    func testPendingRequestCannotBeRetiredByAnotherSession() async {
        await MainActor.run {
            let a = IslandEvent(agent: "claude", sessionID: "a", phase: .approval, metadata: ["requestID": "test"])
            let got = Received()
            let m = preview()
            m.receive(a) { got.push($0) }
            m.receive(.init(agent: "claude", sessionID: "b", phase: .idle, metadata: ["resolvedRequestID": "test"]))
            XCTAssertTrue(got.values.isEmpty)
            XCTAssertTrue(m.answer(a, .init(.deny)))
            XCTAssertEqual(got.values, [.init(.deny)])
        }
    }
    func testHidingOrChangingPolicyRelinquishesDecision() async {
        await MainActor.run {
            let m = preview()
            let received = Received()
            let e = IslandEvent(agent: "claude", sessionID: "first", phase: .approval, metadata: ["requestID": "id-a"])
            m.receive(e) { received.push($0) }
            m.settings.nativeClaude = true
            XCTAssertEqual(received.values, [.init(.passthrough)])
            XCTAssertFalse(m.answer(e, .init(.allow)))
            m.settings.nativeClaude = false
            m.receive(e) { received.push($0) }
            m.settings.showIsland = false
            XCTAssertEqual(received.values.count, 2)
            XCTAssertEqual(m.coordinator.awaiting, 0)
            m.receive(e) { received.push($0) }
            XCTAssertEqual(received.values.count, 3)
            XCTAssertNil(m.current?.current.requestID)
        }
    }
    func testFocusedApprovalMustBeVisible() async {
        await MainActor.run {
            let m = preview()
            let got = Received()
            for n in 1...12 {
                let e = IslandEvent(
                    agent: "codex", sessionID: "test\(n)", phase: .approval, metadata: ["requestID": "r\(n)"])
                m.receive(e) { got.push($0) }
            }
            m.expand(.usage)
            XCTAssertFalse(m.handleKey(code: kVK_ANSI_Y, flags: .control))
            m.expand(.sessions)
            let key = m.visible[11].id
            m.select(key)
            XCTAssertTrue(m.rows.contains(where: { $0.id == key }))
            XCTAssertTrue(m.handleKey(code: kVK_ANSI_N, flags: .control))
            XCTAssertEqual(got.values, [.init(.deny)])
            m.coordinator.finish()
        }
    }
    func testPlanDraftDoesNotSurviveRequestChange() async {
        await MainActor.run {
            let m = preview()
            let got = Received()
            for n in 1...2 {
                m.receive(.init(agent: "claude", sessionID: "a\(n)", phase: .plan, metadata: ["requestID": "p\(n)"])) {
                    got.push($0)
                }
            }
            m.select("claude:a1")
            m.feedback = "private first draft"
            m.select("claude:a2")
            XCTAssertTrue(m.feedback.isEmpty)
            m.coordinator.finish()
        }
    }
}

extension IslandAppTests {
    func testApprovalKeysRequireAVisibleRequest() async {
        await MainActor.run {
            let m = preview()
            let e = IslandEvent(agent: "claude", sessionID: "x", phase: .approval, metadata: ["requestID": "r"])
            let got = Received()
            m.receive(e) { got.push($0) }
            m.expand()
            m.registerTargets([])
            XCTAssertFalse(m.handleKey(code: kVK_ANSI_Y, flags: .control))
            m.registerTargets(["some-other-token"])
            XCTAssertFalse(m.handleKey(code: kVK_ANSI_Y, flags: .control))
            m.registerTargets(["r"])
            XCTAssertTrue(m.handleKey(code: kVK_ANSI_N, flags: .control))
            XCTAssertEqual(got.values, [.init(.deny)])
        }
    }
    func testBatchRejectsChangedOrMixedQueues() async {
        await MainActor.run {
            let m = preview()
            let got = Received()
            for id in ["a", "b"] {
                let request = IslandEvent(
                    agent: "claude", sessionID: "x", phase: .approval, metadata: ["requestID": id])
                m.receive(request) { got.push($0) }
            }
            let approvedSet = m.visible[0].pending
            let c = IslandEvent(agent: "claude", sessionID: "x", phase: .approval, metadata: ["requestID": "c"])
            m.receive(c) { got.push($0) }
            XCTAssertFalse(m.answerReviewed(approvedSet, .allow))
            XCTAssertTrue(got.values.isEmpty)
            let current = m.visible[0].pending
            XCTAssertFalse(m.answerReviewed(current, .allowSession))
            XCTAssertTrue(m.answerReviewed(current, .deny))
            XCTAssertEqual(got.values.map(\.action), [.deny, .deny, .deny])
            XCTAssertFalse(m.answerReviewed(current, .allow))
        }
    }
    func testCustomPanelKeysAndModifierConflict() async {
        await MainActor.run {
            let m = preview()
            XCTAssertFalse(m.settings.record(KeyChord(kVK_ANSI_N, []), for: "approve"))
            XCTAssertFalse(m.settings.record(KeyChord(kVK_ANSI_1, [.control]), for: "approve"))
            XCTAssertTrue(m.settings.record(KeyChord(kVK_ANSI_X, []), for: "approve"))
            m.receive(.init(agent: "claude", sessionID: "xx", phase: .approval)) { _ in }
            m.expand()
            XCTAssertFalse(m.handleKey(code: kVK_ANSI_Y, flags: .control))
            XCTAssertTrue(m.handleKey(code: kVK_ANSI_X, flags: .control))
            XCTAssertEqual(m.coordinator.awaiting, 0)
        }
    }
    func testRepeatedDemoReplayNeverCreatesGhostCards() async {
        await MainActor.run {
            let m = preview()
            DemoScene.approval.seed(m)
            DemoScene.question.seed(m)
            XCTAssertEqual(m.coordinator.awaiting, 1)
            XCTAssertEqual(m.current?.phase, .question)
            DemoScene.queue.seed(m)
            XCTAssertEqual(m.coordinator.awaiting, 3)
            DemoScene.team.seed(m)
            XCTAssertEqual(m.coordinator.awaiting, 0)
            XCTAssertEqual(m.visible.count, 1)
            XCTAssertEqual(m.coordinator.board.children(of: m.visible[0].id).count, 3)
        }
    }
}
