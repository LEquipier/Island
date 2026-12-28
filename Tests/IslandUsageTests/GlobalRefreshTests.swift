import SwiftUI
import Foundation
import XCTest
@testable import IslandUsage

@MainActor final class GlobalRefreshTests: XCTestCase {
    private func fixture() throws -> UsageCenter {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "Tests.Refresh." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let center = UsageCenter(root: home.appendingPathComponent(".island"), home: home, defaults: defaults)
        center.preferences.soundsEnabled = false
        center.preferences.hideAccountEmails = true
        addTeardownBlock {
            await center.stop()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        return center
    }

    private func seed(_ center: UsageCenter) -> [UsageReading] {
        let inputs = [("codex", "A"), ("codex", "B"), ("claude", "C"), ("cursor", ""), ("agy", "")]
        return inputs.map { provider, account in
            let sample = UsageReading(provider: provider, account: account, windows: [.init(label: "7d", usedPercent: 25)])
            XCTAssertTrue(center.accept(.init(source:provider, reading:sample), baseline:true))
            return sample
        }
    }

    func testGlobalButtonStartsAllCardsAndDisallowsDuplicateRequests() async throws {
        let center = try fixture()
        center.start()
        let cards = seed(center)
        center.refresh()
        XCTAssertEqual(center.refreshingCards, Set(cards.map(\.id)))
        XCTAssertTrue(center.networkBusy.isEmpty, "Local-only accounts should not start CLI requests")
        let overlapping = await center.refreshCard(cards[0])
        XCTAssertEqual(overlapping, .unchanged)
        XCTAssertEqual(center.refreshingCards.count, 5)
        center.refresh()
        XCTAssertEqual(center.refreshingCards.count, 5)
        center.stop()
        XCTAssertTrue(center.refreshingCards.isEmpty)
    }
}

extension GlobalRefreshTests {
    private func waitUntil(_ ready: () -> Bool) async throws {
        let limit = Date().addingTimeInterval(6)
        while !ready() && Date() < limit { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(ready())
    }

    func testResultsAreScopedAndOldFeedbackExpires() async throws {
        let center = try fixture()
        center.start()
        let rows = seed(center)
        center.selectProvider(rows[1].id)
        center.refresh()
        for row in rows {
            XCTAssertTrue(center.cardBusy(row))
            XCTAssertFalse(center.individualBusy(row))
        }
        var updated = rows[0]
        updated.updatedAt.addTimeInterval(1)
        updated.windows[0].usedPercent = 54
        center.accept(.init(source: "codex", reading: updated), baseline: true)
        center.accept(.init(source: "agy", failure: .network, timestamp: Date().addingTimeInterval(1)))
        try await waitUntil { center.refreshingCards.isEmpty }
        XCTAssertEqual(center.cardResults[rows[0].id], .updated)
        XCTAssertEqual(center.cardResults[rows[1].id], .unchanged)
        XCTAssertEqual(center.cardResults[rows[2].id], .unchanged)
        XCTAssertEqual(center.cardResults[rows[3].id], .unchanged)
        XCTAssertEqual(center.cardResults[rows[4].id], .failed)
        XCTAssertEqual(center.preferredReading?.id, rows[1].id)
        XCTAssertEqual(center.readings.first(where: { $0.id == rows[1].id })?.updatedAt, rows[1].updatedAt)
        try await waitUntil { center.cardResults.isEmpty }
    }

    func testFastCardsFinishBeforeSlowSourceAndCancelOnDisable() async throws {
        let center = try fixture()
        center.start()
        let rows = seed(center)
        let pending = Task<Void, Never> { try? await Task.sleep(for: .seconds(15)) }
        defer { pending.cancel() }
        center.sourceTasks["agy"] = pending
        center.refresh()
        try await waitUntil { center.cardResults[rows[0].id] != nil }
        XCTAssertTrue(center.cardBusy(rows[4]))
        XCTAssertFalse(center.cardBusy(rows[0]))
        center.preferences.enabled = false
        pending.cancel()
        await Task.yield()
        XCTAssertTrue(center.refreshingCards.isEmpty)
        XCTAssertTrue(center.cardResults.isEmpty)
    }

    func testGlobalRefreshActuallyReadsUpdatedCursorAndDrainsScriptOnce() async throws {
        let center = try fixture()
        let source = UsageSource(name: "Sample")
        center.preferences.sources = [source]
        let folder = center.home.appendingPathComponent("Library/Application Support/orca")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stamp = Int(Date().timeIntervalSince1970) - 120
        func save(_ n: Int) throws {
            let body: [String:Any] = ["version": 1, "series": ["local|cursor|default|Cursor Models":
                ["windowMinutes": 10080, "points": [[stamp + n, n, stamp + 3600]]] as [String:Any]]]
            try JSONSerialization.data(withJSONObject: body).write(to: folder.appendingPathComponent("orca-usage-readings.json"), options: .atomic)
        }
        try save(10)
        center.start()
        try await waitUntil { !center.readings.isEmpty && !center.isRefreshing }
        let cursor = try XCTUnwrap(center.readings.first)
        try save(35)
        let push = UsageBridge.handle(arguments: ["usage","push","--source",source.id],
            stdin: Data(#"{"windows":[{"label":"5h","used_percent":32}]}"#.utf8), root: center.root)
        XCTAssertEqual(push.status, 0)
        center.refresh()
        XCTAssertTrue(center.cardBusy(cursor))
        try await waitUntil { center.refreshingCards.isEmpty }
        XCTAssertEqual(center.readings.first(where: { $0.id == cursor.id })?.windows.first?.usedPercent, 35)
        XCTAssertEqual(center.cardResults[cursor.id], .updated)
        XCTAssertEqual(center.readings.first(where: { $0.provider == source.id })?.windows.first?.usedPercent, 32)
        XCTAssertEqual(center.cardResults[source.id + ":"], .updated)
    }
}

extension GlobalRefreshTests {
    func testDashboardClickStartsEveryVisibleProvider() async throws {
        _ = NSApplication.shared
        let center = try fixture()
        center.start()
        let rows = seed(center)
        try await waitUntil { !center.isRefreshing }
        let frame = CGRect(x: -10000, y: -10000, width: 610, height: 448)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: UsageDashboard(center: center).background(Color.black))
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(frame, display: true)
        panel.alphaValue = 0.01
        panel.orderBack(nil)
        defer {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        try await Task.sleep(for: .milliseconds(180))
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(panel.isKeyWindow)
        func capture(_ phase: String) throws {
            guard let directory = ProcessInfo.processInfo.environment["ISLAND_TEST_REFRESH_CAPTURE"] else { return }
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(phase + ".png"))
        }
        try capture("before")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: frame.width - 8, y: frame.height - 12),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context:nil, eventNumber: type == .leftMouseDown ? 1 : 2,
                clickCount:1, pressure:type == .leftMouseDown ? 1 : 0))
            panel.sendEvent(click)
        }
        try await Task.sleep(for: .milliseconds(80))
        try capture("busy")
        XCTAssertTrue(rows.allSatisfy { center.cardBusy($0) })
        XCTAssertFalse(rows.contains(where: { center.individualBusy($0) }))
        try await waitUntil { center.refreshingCards.isEmpty }
        try await Task.sleep(for: .milliseconds(80))
        try capture("feedback")
        XCTAssertEqual(center.cardResults.count, rows.count)
        XCTAssertTrue(center.cardResults.values.allSatisfy { $0 == .unchanged })
    }
}
