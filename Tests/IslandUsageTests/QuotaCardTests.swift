import SwiftUI
import XCTest

@testable import IslandUsage

final class QuotaCardTests: XCTestCase {
    func testRowsMeasureTallestSiblingAndShareTheTrailingRow() {
        let heights: [CGFloat] = [80, 142, 86, 112, 102]
        let plan = QuotaGrid.Plan(width: 608, count: 5) { i, _ in heights[i] }
        XCTAssertEqual(plan.frames.map(\.height), [142, 142, 112, 112, 102])
        XCTAssertEqual(plan.frames.map(\.width), [300, 300, 300, 300, 608])
        XCTAssertEqual(plan.frames.map(\.minY), [0, 0, 150, 150, 270])
        XCTAssertEqual(plan.height, 372)
        XCTAssertEqual(plan.frames[1].maxX, 608)
    }
    func testLayoutFitsNarrowWideAndEmptyPanels() {
        for w: CGFloat in [185, 370, 511, 768, 1040] {
            for n in 0..<20 {
                let plan = QuotaGrid.Plan(width: w, count: n) { i, _ in CGFloat(65 + i) }
                XCTAssertEqual(plan.frames.count, n)
                XCTAssertEqual(plan.frames.last?.maxY ?? 0, plan.height)
                for (i, r) in plan.frames.enumerated() {
                    XCTAssertLessThanOrEqual(r.maxX, w + 0.01)
                    XCTAssertFalse(plan.frames.prefix(i).contains(where: { $0.intersects(r) }))
                }
            }
        }
    }
    func testProfileJoinsAreExactAndAmbiguousAccountsAreIgnored() {
        let home = URL(fileURLWithPath: "/tmp/home")
        let local = QuotaAccounts.Login(email: "a@example.invalid", providerAccountId: "one")
        var managed = QuotaAccounts.Login(
            id: UUID().uuidString, email: "b@example.invalid", providerAccountId: "two", workspaceAccountId: "two")
        var list = QuotaAccounts.Directory(accounts: [managed], systemDefault: local)
        let first = "ID · " + localID("one", count: 4)
        let second = "ID · " + localID("two", count: 4)
        let map = QuotaAccounts.codexRoutes(list, home: home)
        XCTAssertEqual(map[first]?.email, local.email)
        XCTAssertEqual(map[second]?.email, managed.email)
        XCTAssertNotEqual(map[first]?.directory, map[second]?.directory)
        managed.workspaceAccountId = "one"
        list.accounts = [managed]
        XCTAssertNil(QuotaAccounts.codexRoutes(list, home: home)[first])
        managed.id = "../elsewhere"
        list.accounts = [managed]
        XCTAssertNil(QuotaAccounts.codexRoutes(list, home: home)[second])
        XCTAssertNil(QuotaAccounts.email("bad\naddress@example.invalid"))
    }
    func testAnonymousAgyNeedsAUniqueMatchingActiveProfile() {
        let now = Date()
        let login = QuotaAccounts.Login(id: "managed", email: "active@example.invalid")
        var listing = QuotaAccounts.Directory(accounts: [login], currentAccount: login, activeAccountId: "managed")
        var reading = UsageReading(
            provider: "agy",
            windows: [
                .init(label: "Gemini 5h", usedPercent: 10, resetsAt: now.addingTimeInterval(300)),
                .init(label: "Gemini 7d", usedPercent: 75, resetsAt: now.addingTimeInterval(4000)),
            ])
        reading.origin = "agy-cli"
        var candidate = reading
        candidate.origin = "orca"
        candidate.desktopReference = localID("managed")
        XCTAssertEqual(QuotaAccounts.agyEmail(reading, desktop: [candidate], listing: listing), login.email)
        XCTAssertNil(QuotaAccounts.agyEmail(reading, desktop: [candidate, candidate], listing: listing))
        listing.activeAccountId = "other"
        XCTAssertNil(QuotaAccounts.agyEmail(reading, desktop: [candidate], listing: listing))
        listing.activeAccountId = login.id
        candidate.windows.removeLast()
        XCTAssertNil(QuotaAccounts.agyEmail(reading, desktop: [candidate], listing: listing))
    }
    @MainActor func testCardEmailIsDisplayOnlyAndRespectsPrivacy() throws {
        let center = UsageCenter.preview()
        let address = "local@example.invalid"
        let snapshot = try CodexQuota.snapshot(
            account: ["account": ["email": address, "accountId": "test"]],
            limits: ["primary": ["usedPercent": 22, "windowDurationMins": 300]], now: Date())
        center.codexSnapshot = snapshot
        XCTAssertEqual(center.cardLabel(snapshot.reading), address)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(snapshot.reading), as: UTF8.self).contains(address))
        center.preferences.hideAccountEmails = true
        XCTAssertFalse(center.cardLabel(snapshot.reading).contains("@"))
        center.preferences.accountNames[snapshot.reading.id] = "Work"
        XCTAssertEqual(center.cardLabel(snapshot.reading), "Work")
    }
    @MainActor func testLocalRefreshReturnsNewDataWithoutTouchingAnotherSource() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = home.appendingPathComponent(".island")
        let folder = home.appendingPathComponent("Library/Application Support/orca")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let prefs = "IslandTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: prefs))
        let center = UsageCenter(root: root, home: home, defaults: defaults)
        defer {
            center.stop()
            defaults.removePersistentDomain(forName: prefs)
            try? FileManager.default.removeItem(at: home)
        }
        center.preferences.soundsEnabled = false
        let stamp = Int(Date().timeIntervalSince1970) - 50
        func save(_ n: Int) throws {
            let body: [String: Any] = [
                "version": 1,
                "series": [
                    "local|cursor|default|Cursor Models": [
                        "windowMinutes": 10080, "points": [[stamp + n, n, stamp + 3600]],
                    ] as [String: Any]
                ],
            ]
            try JSONSerialization.data(withJSONObject: body).write(
                to: folder.appendingPathComponent("orca-usage-readings.json"), options: .atomic)
        }
        try save(4)
        center.start()
        for _ in 0..<100 where center.readings.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let cursor = try XCTUnwrap(center.readings.first)
        let secondary = UsageReading(provider: "codex", windows: [.init(label: "7d", usedPercent: 33)])
        center.accept(.init(source: "codex", reading: secondary), baseline: true)
        try save(9)
        let result = await center.refreshCard(cursor)
        XCTAssertEqual(result, .updated)
        let latest = try XCTUnwrap(center.readings.first(where: { $0.provider == "cursor" }))
        XCTAssertEqual(latest.windows.first?.usedPercent, 9)
        XCTAssertTrue(center.readings.contains(secondary))
        let repeatResult = await center.refreshCard(latest)
        XCTAssertEqual(repeatResult, .unchanged)
        XCTAssertTrue(center.refreshingCards.isEmpty)
        XCTAssertTrue(center.networkBusy.isEmpty)
    }
}

extension QuotaCardTests {
    func testOneProviderOneCardKeepsAccountDataIsolated() throws {
        let first = UsageReading(
            provider: "codex", account: "one", plan: "pro", windows: [.init(label: "7d", usedPercent: 20)])
        var second = UsageReading(
            provider: "codex", account: "two", plan: "pro", windows: [.init(label: "7d", usedPercent: 43)])
        let claude = UsageReading(provider: "claude", account: "three", windows: [.init(label: "5h", usedPercent: 23)])
        let list = QuotaInventory.displayOrder([first, claude, second], preferred: second.id)
        let groups = QuotaInventory.groups(list)
        XCTAssertEqual(groups.map(\.id), ["codex", "claude"])
        XCTAssertEqual(groups.first?.accounts, [second, first])
        XCTAssertEqual(groups.first?.commonPlan, "pro")
        XCTAssertEqual(QuotaInventory.groups([first]).first?.accounts, [first])
        second.plan = "plus"
        XCTAssertNil(QuotaInventory.groups([first, second]).first?.commonPlan)
        XCTAssertTrue(QuotaInventory.groups([]).isEmpty)
    }
    func testClaudeFiveHourGapsAreNotZeroAndOnlyApplyToKnownPlans() throws {
        let now = Date()
        let week = UsageWindow(label: "7d", usedPercent: 40, resetsAt: now.addingTimeInterval(86400))
        var row = UsageReading(provider: "claude", plan: "Max 5x", windows: [week])
        XCTAssertTrue(row.needsFiveHourReading)
        row.plan = "Pro"
        XCTAssertTrue(row.needsFiveHourReading)
        row.plan = "Unknown"
        XCTAssertFalse(row.needsFiveHourReading)
        row.windows.insert(.init(label: "5h", usedPercent: 0, resetsAt: now.addingTimeInterval(45)), at: 0)
        XCTAssertFalse(row.needsFiveHourReading)
        let expired = try XCTUnwrap(row.visibleQuota(at: now.addingTimeInterval(46)))
        XCTAssertTrue(expired.needsFiveHourReading)
        XCTAssertEqual(expired.windows, [week])
        row.provider = "codex"
        XCTAssertFalse(row.visibleQuota(at: now.addingTimeInterval(46))?.needsFiveHourReading ?? true)
    }
    func testDesktopKnowsAboutAnExpiredShortWindowWithoutOverwritingRealWeeklyReset() throws {
        let now = Date()
        let weekly = UsageWindow(label: "7d", usedPercent: 75, resetsAt: now.addingTimeInterval(1200))
        var saved = UsageReading(provider: "claude", windows: [weekly], updatedAt: now.addingTimeInterval(-30000))
        saved.origin = "migration"
        var desktop = saved
        desktop.origin = "claude-desktop"
        desktop.observedFiveHour = true
        desktop.windows[0].resetsAt = nil
        let result = QuotaInventory.resolve(
            stored: [saved], desktop: [desktop], preferences: .init(), agyFailed: false, now: now)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.windows, [weekly])
        XCTAssertEqual(result.first?.needsFiveHourReading, true)
    }
}
