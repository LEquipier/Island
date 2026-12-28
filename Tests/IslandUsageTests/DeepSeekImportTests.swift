import Foundation
import XCTest
@testable import IslandUsage

final class DeepSeekImportTests: XCTestCase {
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func write(_ value: String, at url: URL, permissions: Int = 0o600) throws {
        try Data(value.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    func testVersionedRefsWinAndNeverReadOtherSectionsOrFallback() throws {
        let root = try folder()
        let path = root.appendingPathComponent(".credentials.yaml")
        try write("""
        version: 1
        refs:
          OTHER_PROVIDER: sk-unrelated
          DEEPSEEK_API_KEY: 'sk-example-fixture' # official API
        records:
          DEEPSEEK_API_KEY: sk-never-import
        """, at: path)
        // A valid stored value must not touch even a disallowed fallback.
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".env"), withDestinationURL: path)
        XCTAssertEqual(try DeepSeekImport.key(in: root), "sk-example-fixture")
    }

    func testEnvironmentFallbackHandlesQuotesAndExportWithoutSearchingParents() throws {
        let root = try folder()
        let selected = root.appendingPathComponent("selected")
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        try write("DEEPSEEK_API_KEY=sk-wrong-parent", at: root.appendingPathComponent(".env"))
        XCTAssertThrowsError(try DeepSeekImport.key(in: selected))
        try write("""
        version: 1
        refs:
          OTHER_PROVIDER: sk-unrelated
        records:
          DEEPSEEK_API_KEY: sk-never-import
        """, at: selected.appendingPathComponent(".credentials.yaml"))
        try write("\u{feff}# DEEPSEEK_API_KEY=sk-comment\r\nexport DEEPSEEK_API_KEY = \"sk-env-fixture\" # ok\r\n",
                  at: selected.appendingPathComponent(".env"), permissions: 0o644)
        XCTAssertEqual(try DeepSeekImport.key(in: selected), "sk-env-fixture")
    }

    func testInvalidOrExecutableContentIsRejectedWithoutFallback() throws {
        let root = try folder()
        let yaml = root.appendingPathComponent(".credentials.yaml")
        let env = root.appendingPathComponent(".env")
        for value in ["$(echo sk-no)", "$OTHER", "sk-one; echo more", "sk-****", "sk-one\nDEEPSEEK_API_KEY=sk-two"] {
            try write("DEEPSEEK_API_KEY=" + value, at: env)
            XCTAssertThrowsError(try DeepSeekImport.key(in: root))
        }
        try write("OTHER='multi\nDEEPSEEK_API_KEY=sk-embedded\nline'", at: env)
        XCTAssertThrowsError(try DeepSeekImport.key(in: root))
        try write("DEEPSEEK_API_KEY=sk-backup", at: env)
        for invalid in ["version: 2\nrefs:\n  DEEPSEEK_API_KEY: sk-other",
                        "version: 1\nrefs:\n  DEEPSEEK_API_KEY: *another",
                        "version: 1\nrefs:\n  DEEPSEEK_API_KEY: sk-first\n  DEEPSEEK_API_KEY: sk-second"] {
            try write(invalid, at: yaml)
            XCTAssertThrowsError(try DeepSeekImport.key(in: root))
        }
    }

    func testDisallowsLinkedNonRegularOversizeOrUntrustedFiles() throws {
        let root = try folder()
        let target = root.appendingPathComponent("target")
        let file = root.appendingPathComponent(".credentials.yaml")
        let text = "version: 1\nrefs:\n  DEEPSEEK_API_KEY: sk-test-value"
        try write(text, at: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertThrowsError(try DeepSeekImport.key(in: root))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertThrowsError(try DeepSeekImport.key(in: root))
        try FileManager.default.removeItem(at: file)
        try write(text, at: file, permissions: 0o644)
        XCTAssertThrowsError(try DeepSeekImport.key(in: root))
        try write(text + "\n#" + String(repeating: "a", count: 262144), at: file)
        XCTAssertThrowsError(try DeepSeekImport.key(in: root))
        try write(text + "\0", at: file)
        XCTAssertThrowsError(try DeepSeekImport.key(in: root))
    }

    func testDeduplicationOnlyConsultsSavedDeepSeekSourcesAndKeepsSameAccount() throws {
        var previous = UsageSource(kind: .deepseek, name: "Original")
        previous.enabled = false
        let newSource = UsageSource(kind: .deepseek, name: "Additional")
        let others = [UsageSource(kind: .relay, name: "Relay"), previous]
        let key = "sk-offline-example"
        func read(_ id: String) -> Data? {
            XCTAssertEqual(id, previous.id)
            return Data(key.utf8)
        }
        XCTAssertFalse(try DeepSeekImport.needsWrite(key, for: previous, label: nil, sources: others, read: read))
        XCTAssertTrue(try DeepSeekImport.needsWrite("sk-another-key", for: newSource, label: nil, sources: others, read: read))
        XCTAssertThrowsError(try DeepSeekImport.needsWrite(key, for: newSource, label: nil, sources: others, read: read)) {
            XCTAssertEqual($0 as? DeepSeekImport.Failure, .duplicate)
        }
        XCTAssertThrowsError(try DeepSeekImport.needsWrite(key, for: newSource, label: "Work " + key, sources: [], read: read)) {
            XCTAssertEqual($0 as? DeepSeekImport.Failure, .exposed)
        }
        XCTAssertThrowsError(try DeepSeekImport.needsWrite(key, for: newSource, label: nil, sources: others) { _ in throw UsageFailure.auth })
    }

    @MainActor func testManualModeAndAccountLabelsSurviveEditingWithBlankKey() throws {
        let root = try folder()
        let suite = "IslandDeepSeekTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = UsageCenter(root: root, home: root, defaults: defaults)
        let source = UsageSource(kind: .deepseek, name: "Offline", refreshMinutes: 0)
        let second = UsageSource(kind: .deepseek, name: "Unaffected", refreshMinutes: 15)
        center.preferences.sources = [source, second]
        center.preferences.accountNames[UsageReading.id(second.id, "")] = "Studio"
        // A blank edit keeps the existing item. The center is never started.
        try center.saveSource(source, token: "", accountLabel: "  Personal  ")
        let prefs = UsagePreferences.load(from: defaults)
        XCTAssertEqual(prefs.sources, [source, second])
        XCTAssertEqual(prefs.sources.first?.refreshMinutes, 0)
        XCTAssertEqual(prefs.accountNames[UsageReading.id(second.id, "")], "Studio")
        XCTAssertEqual(center.accountTitle(provider: source.id, account: ""), "Personal")
        XCTAssertEqual(center.sourceTitle(source), "Offline · Personal")
        XCTAssertEqual(center.sourceTitle(second), "Unaffected · Studio")
        XCTAssertTrue(center.networkBusy.isEmpty)
        XCTAssertTrue(center.sourceTasks.isEmpty)
    }
}
