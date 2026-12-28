import Darwin
import Foundation
import XCTest
@testable import IslandUsage

final class DesktopQuotaReaderTests: XCTestCase {
    private typealias Object = [String: Any]
    private let now = Date(timeIntervalSince1970: 1_820_000_000)
    private var t: Double { now.timeIntervalSince1970 }
    private let orca = "orca/orca-usage-readings.json"
    private let claude = "Claude/plan-usage-history.json"

    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("Quota-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    @discardableResult
    private func write(_ object: Object, _ path: String, in home: URL) throws -> URL {
        let url = home.appendingPathComponent("Library/Application Support").appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)
        return url
    }

    private func series(_ minutes: Int, _ points: [[Any]]) -> Object {
        ["windowMinutes": minutes, "points": points]
    }

    private func sample(_ observed: Double, _ org: String, _ percentages: Object) -> Object {
        ["t": observed * 1000, "org": org, "u": percentages]
    }

    func testOrcaModelGroupsKeepTheirOwnTimestampsAndOnlyUseLocalSeries() throws {
        let home = try temporaryHome()
        let rows: Object = [
            "local|antigravity|fixture-account|gemini-5h": series(300, [[t-90, 9, t+500], [t-200, 4, t+500]]),
            "local|antigravity|fixture-account|gemini-weekly": series(10_080, [[t-80, 86.5, t+3500]]),
            "local|antigravity|fixture-account|3p-5h": series(300, [[t-70, 0, t+600]]),
            "local|antigravity|fixture-account|3p-weekly": series(10_080, [[t-60, 100, t+4000]]),
            "local|antigravity|old-account|gemini-weekly": series(10_080, [[t-900, 77, t]]),
            "remote|antigravity|other-account|gemini-weekly": series(10_080, [[t, 81, t+400]]),
            "local|codex|default|weekly": series(10_080, [[t, 44, t+1000]]),
            "local|gemini|default|weekly": series(10_080, [[t, 55, t+1000]])
        ]
        try write(["version": 1, "series": rows], orca, in: home)
        var reader = DesktopQuotaReader(home: home)
        let results = reader.read(now: now, disabled: [])
        XCTAssertEqual(results.count, 1)
        let row = try XCTUnwrap(results.first)
        XCTAssertEqual(row.provider, "agy")
        XCTAssertEqual(row.name, "Antigravity")
        XCTAssertEqual(row.origin, "orca")
        XCTAssertEqual(row.account, "")
        XCTAssertEqual(row.updatedAt, now.addingTimeInterval(-60))
        XCTAssertEqual(row.windows.map(\.label), ["Gemini 5h", "Gemini 7d", "Claude & GPT 5h", "Claude & GPT 7d"])
        XCTAssertEqual(row.windows.map(\.usedPercent), [9, 86.5, 0, 100])
        XCTAssertEqual(row.windows.compactMap(\.durationMinutes), [300, 10_080, 300, 10_080])
        XCTAssertEqual(row.windows.compactMap(\.observedAt), [-90, -80, -70, -60].map(now.addingTimeInterval))
        XCTAssertEqual(row.windows.compactMap(\.resetsAt), [500, 3500, 600, 4000].map(now.addingTimeInterval))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("fixture-account"))
    }

    func testCursorHistoricalSamplesKeepTheirRealFutureResetAndExpireIndependently() throws {
        let home = try temporaryHome()
        let rows: Object = [
            "local|cursor|default|Cursor Models": series(10_080, [[t-5*86400, 0, t+30]]),
            "local|cursor|default|Other Models": series(44_640, [[t-12*86400, 23, t+500]]),
            "local|cursor|default|...": series(10_080, [[t, 93, t+800]])
        ]
        try write(["version": 1, "series": rows], orca, in: home)
        var reader = DesktopQuotaReader(home: home)
        let reading = try XCTUnwrap(reader.read(now: now, disabled: []).first)
        XCTAssertEqual(reading.provider, "cursor")
        XCTAssertEqual(reading.name, "Cursor")
        XCTAssertEqual(reading.windows.map(\.label), ["Cursor Models", "Other Models"])
        XCTAssertEqual(reading.windows.map(\.usedPercent), [0, 23])
        XCTAssertEqual(reading.windows.compactMap(\.durationMinutes), [10_080, 44_640])
        XCTAssertEqual(reading.updatedAt, now.addingTimeInterval(-5*86400))
        let later = try XCTUnwrap(reader.read(now: now.addingTimeInterval(30), disabled: []).first)
        XCTAssertEqual(later.windows.map(\.label), ["Other Models"])
        XCTAssertEqual(later.updatedAt, now.addingTimeInterval(-12*86400))
        XCTAssertTrue(reader.read(now: now.addingTimeInterval(500), disabled: []).isEmpty)
        XCTAssertEqual(reader.parseCount, 1)
    }

    func testMultipleAccountsRemainSeparateAndNamesAreAnonymous() throws {
        let home = try temporaryHome()
        let rows: Object = [
            "local|antigravity|first-private|gemini-5h": series(300, [[t, 25, t+1000]]),
            "local|antigravity|first-private|gemini-weekly": series(10_080, [[t, 10, t+2000]]),
            "local|antigravity|second-private|gemini-5h": series(300, [[t, 75, t+100]])
        ]
        try write(["version": 1, "series": rows], orca, in: home)
        try write(["version": 2, "samples": [sample(t, "org-first", ["fh": 11]), sample(t, "org-second", ["sd": 42])]],
                  claude, in: home)
        var reader = DesktopQuotaReader(home: home)
        let all = reader.read(now: now, disabled: [])
        XCTAssertEqual(Set(all.map(\.id)).count, 4)
        XCTAssertTrue(all.allSatisfy { !$0.account.isEmpty })
        let bytes = try JSONEncoder().encode(all)
        for raw in ["first-private", "second-private", "org-first", "org-second", home.path] {
            XCTAssertNil(bytes.range(of: Data(raw.utf8)))
        }
        let active = all.filter { $0.provider == "agy" }
        XCTAssertEqual(active.first { $0.windows.count == 2 }?.windows.map(\.usedPercent), [25, 10])
        XCTAssertEqual(active.first { $0.windows.count == 1 }?.windows.map(\.usedPercent), [75])
        XCTAssertTrue(all.filter { $0.provider == "claude" }.allSatisfy { $0.windows.count == 1 })
        let single = reader.read(now: now.addingTimeInterval(100), disabled: ["claude"])
        XCTAssertEqual(single.map(\.account), [""])
        XCTAssertEqual(single.first?.windows.map(\.usedPercent), [25, 10])
    }

    func testClaudeHistoryExpiresByEachObservedWindowWithoutInventingAReset() throws {
        let home = try temporaryHome()
        let samples = [
            sample(t-3_600, "primary", ["fh": 45.5]), sample(t-7_200, "primary", ["fh": 12, "sd": 70]),
            sample(t-10, "primary", ["other": 90]), sample(t-8*86400, "expired", ["sd": 44]),
            sample(t+100, "future", ["sd": 99])
        ]
        try write(["version": 2, "samples": samples], claude, in: home)
        var reader = DesktopQuotaReader(home: home)
        let all = reader.read(now: now, disabled: [])
        XCTAssertEqual(all.count, 1)
        let row = try XCTUnwrap(all.first)
        XCTAssertEqual(row.provider, "claude")
        XCTAssertEqual(row.name, "Claude")
        XCTAssertEqual(row.origin, "claude-desktop")
        XCTAssertEqual(row.account, "")
        XCTAssertEqual(row.windows.map(\.label), ["5h", "7d"])
        XCTAssertEqual(row.windows.map(\.usedPercent), [45.5, 70])
        XCTAssertEqual(row.windows.compactMap(\.observedAt), [-3600, -7200].map(now.addingTimeInterval))
        XCTAssertTrue(row.windows.allSatisfy { $0.resetsAt == nil })
        XCTAssertEqual(row.updatedAt, now.addingTimeInterval(-3600))
        XCTAssertEqual(row.validUntil, now.addingTimeInterval(7*86400-7200))
        let weekly = reader.read(now: now.addingTimeInterval(4*3600), disabled: [])
        XCTAssertEqual(weekly.first?.windows.map(\.label), ["7d"])
        XCTAssertEqual(weekly.first?.updatedAt, now.addingTimeInterval(-7200))
        XCTAssertTrue(reader.read(now: now.addingTimeInterval(7*86400-7200), disabled: []).isEmpty)
        XCTAssertEqual(reader.parseCount, 1)
    }

    func testInvalidTypesUnknownVersionsAndUntrustedWindowsAreRejected() throws {
        let home = try temporaryHome()
        let rows: Object = [
            "local|antigravity|a|gemini-weekly": series(300, [[t, 80, t+500]]),
            "local|antigravity|b|gemini-5h": series(300, [[t, true, t+50], [t, 200, t+100], [t, -1, t+80]]),
            "local|antigravity|c|3p-5h": series(300, [[t, 75, NSNull()], [t, 20, (t+200)*1000]]),
            "local|cursor|a|Cursor Models": series(10_080, [[t+5, 11, t+200], [t, "48", t+800]]),
            "local|cursor|a|Other Models": series(44_640, [[t-500, 22, t+400], [t-200, 8, t-1]]),
            "local|cursor||Cursor Models": series(10_080, [[t, 29, t+200]])
        ]
        try write(["version": 1, "series": rows], orca, in: home)
        try write(["version": 2, "samples": [sample(t, "org", ["fh": false, "sd": 110]),
                                              sample(t/1000, "org", ["sd": 90])]], claude, in: home)
        var reader = DesktopQuotaReader(home: home)
        XCTAssertTrue(reader.read(now: now, disabled: []).isEmpty)
        try write(["version": true, "series": ["local|cursor|default|Cursor Models": series(300, [[t, 20, t+10]])]],
                  orca, in: home)
        try write(["version": 3, "samples": [sample(t, "org", ["sd": 64])]], claude, in: home)
        XCTAssertTrue(reader.read(now: now, disabled: []).isEmpty)
    }

    func testFileStampCacheTransientFailureRecoveryAndDeletion() throws {
        let home = try temporaryHome()
        let first = try write(["version": 2, "samples": [sample(t, "same", ["fh": 26])]], claude, in: home)
        var reader = DesktopQuotaReader(home: home)
        let initial = reader.read(now: now, disabled: [])
        XCTAssertEqual(initial.first?.windows.first?.usedPercent, 26)
        XCTAssertEqual(reader.read(now: now.addingTimeInterval(8), disabled: []), initial)
        XCTAssertEqual(reader.parseCount, 1)
        try Data(#"{"version":2,"samples":["#.utf8).write(to: first)
        XCTAssertEqual(reader.read(now: now, disabled: []), initial)
        XCTAssertEqual(reader.read(now: now, disabled: []), initial)
        XCTAssertEqual(reader.parseCount, 2)
        try write(["version": 2, "samples": [sample(t, "same", ["fh": 63])]], claude, in: home)
        XCTAssertEqual(reader.read(now: now, disabled: []).first?.windows.first?.usedPercent, 63)
        let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: first.path)[.modificationDate] as? Date)
        try write(["version": 2, "samples": [sample(t, "same", ["fh": 72])]], claude, in: home)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: first.path)
        XCTAssertEqual(reader.read(now: now, disabled: []).first?.windows.first?.usedPercent, 72)
        try FileManager.default.removeItem(at: first)
        XCTAssertTrue(reader.read(now: now, disabled: []).isEmpty)
    }

    func testOneBrokenCacheCannotFreezeOtherClientsOrKeepExpiredQuota() throws {
        let home = try temporaryHome()
        let rows: Object = ["local|antigravity|a|gemini-5h": series(300, [[t, 25, t+15]])]
        let orcaFile = try write(["version": 1, "series": rows], orca, in: home)
        try write(["version": 2, "samples": [sample(t, "org", ["fh": 12])]], claude, in: home)
        var reader = DesktopQuotaReader(home: home)
        XCTAssertEqual(reader.read(now: now, disabled: []).count, 2)
        try Data("{".utf8).write(to: orcaFile)
        try write(["version": 2, "samples": [sample(t+3, "org", ["fh": 16])]], claude, in: home)
        let updated = reader.read(now: now.addingTimeInterval(8), disabled: [])
        XCTAssertEqual(updated.flatMap(\.windows).map(\.usedPercent), [25, 16])
        let expired = reader.read(now: now.addingTimeInterval(15), disabled: [])
        XCTAssertEqual(expired.map(\.provider), ["claude"])
        XCTAssertEqual(reader.parseCount, 4)
        try write(["version": 2, "samples": []], claude, in: home)
        XCTAssertTrue(reader.read(now: now.addingTimeInterval(20), disabled: []).isEmpty)
    }

    func testLinkedDirectoriesFilesUnsafePermissionsAndOversizedFilesFailClosed() throws {
        let manager = FileManager.default
        let home = try temporaryHome()
        let document: Object = ["version": 2, "samples": [sample(t, "fixture", ["fh": 23])]]
        let path = try write(document, claude, in: home)
        let copy = home.appendingPathComponent("other.json")
        try manager.copyItem(at: path, to: copy)
        var reader = DesktopQuotaReader(home: home)
        XCTAssertEqual(reader.read(now: now, disabled: []).count, 1)
        try manager.setAttributes([.posixPermissions: 0o666], ofItemAtPath: path.path)
        XCTAssertTrue(reader.read(now: now, disabled: []).isEmpty)
        try manager.removeItem(at: path)
        try manager.createSymbolicLink(at: path, withDestinationURL: copy)
        XCTAssertTrue(reader.read(now: now, disabled: []).isEmpty)
        try manager.removeItem(at: path)
        try manager.linkItem(at: copy, to: path)
        XCTAssertTrue(reader.read(now: now, disabled: []).isEmpty)
        try manager.removeItem(at: path)
        try Data(repeating: 0x20, count: 2 * 1024 * 1024 + 1).write(to: path)
        XCTAssertTrue(reader.read(now: now, disabled: []).isEmpty)
        try manager.removeItem(at: path)
        XCTAssertEqual(mkfifo(path.path, 0o600), 0)
        XCTAssertTrue(reader.read(now: now, disabled: []).isEmpty)
        XCTAssertEqual(reader.parseCount, 1)
        try manager.removeItem(at: path)
        try write(document, claude, in: home)
        let folder = path.deletingLastPathComponent()
        let redirected = home.appendingPathComponent("redirected")
        try manager.moveItem(at: folder, to: redirected)
        try manager.createSymbolicLink(at: folder, withDestinationURL: redirected)
        XCTAssertTrue(reader.read(now: now, disabled: []).isEmpty)
    }

    func testIndexRespectsProviderFiltersAndRefreshesWithoutAnyTranscript() async throws {
        let home = try temporaryHome()
        let rows: Object = ["local|antigravity|a|gemini-5h": series(300, [[t, 45, t+500]]),
                            "local|cursor|default|Cursor Models": series(10_080, [[t, 18, t+100]])]
        try write(["version": 1, "series": rows], orca, in: home)
        try write(["version": 2, "samples": [sample(t, "single", ["sd": 82])]], claude, in: home)
        let index = UsageIndex(home: home, root: home.appendingPathComponent("test-root"))
        let first = await index.desktopQuotas(disabled: ["agy", "claude"], now: now)
        XCTAssertEqual(first.map(\.provider), ["cursor"])
        let second = await index.desktopQuotas(disabled: ["cursor"], now: now)
        XCTAssertEqual(Set(second.map(\.provider)), ["agy", "claude"])
        let allDisabled = await index.desktopQuotas(disabled: ["agy", "cursor", "claude"], now: now)
        XCTAssertTrue(allDisabled.isEmpty)
        try write(["version": 1, "series": [:]], orca, in: home)
        let refreshed = await index.desktopQuotas(disabled: [], now: now)
        XCTAssertEqual(refreshed.map(\.provider), ["claude"])
    }
}
