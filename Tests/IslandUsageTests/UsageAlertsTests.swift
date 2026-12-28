import XCTest
import Foundation
import CryptoKit
import IslandCore
@testable import IslandUsage

final class UsageAlertsTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_791_800_000)

    func testAlertThresholdAndWindowRollover() throws {
        var book = UsageAlertBook()
        let p = UsagePreferences()
        let reset = now.addingTimeInterval(3600)
        func reading(_ value: Double, _ elapsed: Double, next: Date? = nil) -> [UsageAlert.Kind] {
            let when = now.addingTimeInterval(elapsed)
            let item = UsageReading(provider: "claude", windows: [.init(label: "5h", usedPercent: value, resetsAt: next ?? reset)], updatedAt: when)
            return book.evaluate(item, preferences: p, at: when).map(\.kind)
        }
        XCTAssertEqual(reading(50, 0), [])
        XCTAssertEqual(reading(82, 10), [.warning])
        XCTAssertEqual(reading(84, 20), [])
        XCTAssertEqual(reading(92, 30), [.warning])
        XCTAssertEqual(reading(100, 40), [.exhausted])
        XCTAssertEqual(reading(99, 50), [])
        XCTAssertEqual(reading(100, 55), [])
        XCTAssertEqual(reading(100, 3601), [.restored])
        XCTAssertEqual(reading(100, 3602), [])
        XCTAssertEqual(reading(2, 3603, next: reset.addingTimeInterval(18000)), [])
        XCTAssertEqual(reading(81, 3650, next: reset.addingTimeInterval(18000)), [.warning])
        XCTAssertEqual(reading(0, 3700, next: reset.addingTimeInterval(18000)), [.restored])
    }

    func testWalletHysteresisAndAccountIsolation() {
        var book = UsageAlertBook()
        var p = UsagePreferences()
        var source = UsageSource(name: "Studio")
        source.walletThresholds["0:currency:USD"] = 5
        p.sources = [source]
        func below(_ amount: Decimal, _ account: String = "A") -> [UsageAlert.Kind] {
            let value = UsageAmount(value: amount, unit: "USD", isCurrency: true)
            let reading = UsageReading(provider: source.id, account: account, balances: [value], updatedAt: now)
            return book.evaluate(reading, preferences: p, at: now).map(\.kind)
        }
        XCTAssertEqual(below(6), [])
        XCTAssertEqual(below(4.8), [.lowBalance])
        XCTAssertEqual(below(3), [])
        XCTAssertEqual(below(3, "B"), [.lowBalance])
        XCTAssertEqual(below(5), [])
        XCTAssertEqual(below(4.9), [.lowBalance])
    }

    func testResetCardExpiryAndCount() {
        var book = UsageAlertBook()
        let p = UsagePreferences()
        let reading = UsageReading(provider: "codex", resetCards: .init(count: 2, earliestExpiry: now.addingTimeInterval(10 * 86400)), updatedAt: now)
        XCTAssertEqual(book.evaluate(reading, preferences: p, at: now).map(\.kind), [.cardsAdded])
        XCTAssertEqual(book.evaluate(reading, preferences: p, at: now.addingTimeInterval(4 * 86400)).map(\.kind), [.cardsExpiring])
        XCTAssertTrue(book.evaluate(reading, preferences: p, at: now.addingTimeInterval(4 * 86400 + 1)).isEmpty)
        XCTAssertEqual(book.evaluate(reading, preferences: p, at: now.addingTimeInterval(10 * 86400 - 60)).map(\.kind), [.cardsExpiring])
    }

    func testNotificationGateSkipsHistoryAndDuplicates() {
        var gate = SessionNotificationGate()
        var p = UsagePreferences()
        var event = IslandEvent(agent: "claude", sessionID: "s", phase: .completed, timestamp: now, metadata: ["initial":"true"])
        XCTAssertNil(gate.next(event, now: now))
        XCTAssertFalse(SessionNotificationGate.allows(event, preferences: p, muted: false, now: now))
        event.metadata = [:]
        XCTAssertNil(gate.next(event, now: now))
        event.phase = .working
        event.prompt = "one"
        XCTAssertEqual(gate.next(event, now: now), .taskAcknowledge)
        event.prompt = "two"
        _ = gate.next(event, now: now)
        event.prompt = "three"
        XCTAssertEqual(gate.next(event, now: now), .userSpam)
        event.phase = .approval
        event.metadata["requestID"] = "r1"
        XCTAssertEqual(gate.next(event, now: now), .inputRequired)
        XCTAssertNil(gate.next(event, now: now))
        event.metadata["requestID"] = "r2"
        XCTAssertEqual(gate.next(event, now: now), .inputRequired)
        p.expandOnAttention = false
        XCTAssertFalse(SessionNotificationGate.allows(event, preferences: p, muted: false, now: now))
        p.expandOnAttention = true
        XCTAssertTrue(SessionNotificationGate.allows(event, preferences: p, muted: false, now: now))
        XCTAssertFalse(SessionNotificationGate.allows(event, preferences: p, muted: true, now: now))
    }

    func testQuietHoursWrapMidnight() throws {
        var p = UsagePreferences()
        p.quietHours = true
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        func muted(_ time: String) throws -> Bool {
            let date = try XCTUnwrap(Dates.iso8601("2026-12-26T\(time):00Z"))
            return p.soundMuted(at: date, calendar: calendar)
        }
        XCTAssertTrue(try muted("22:00"))
        XCTAssertTrue(try muted("07:59"))
        XCTAssertFalse(try muted("08:00"))
        XCTAssertFalse(try muted("16:00"))
        p.quietStartMinutes = 8 * 60
        p.quietEndMinutes = 10 * 60
        XCTAssertTrue(try muted("09:00"))
        XCTAssertFalse(try muted("20:00"))
    }

    func testBarkPrivateDefaultsAndEncryptedRoundTrip() throws {
        let event = IslandEvent(agent: "codex", sessionID: "hidden-id", phase: .question, cwd: "/Users/test/team", title: "fixture-title",
                                message: "fixture-summary sk-abcdef0123456789 https://invalid.example/path", command: "never echo")
        let plain = try XCTUnwrap(BarkMessage(event: event, detailed: false))
        XCTAssertFalse(plain.body.contains("fixture"))
        XCTAssertFalse(plain.id.contains("hidden-id"))
        let detailed = try XCTUnwrap(BarkMessage(event: event, detailed: true))
        XCTAssertTrue(detailed.body.contains("fixture-title"))
        XCTAssertFalse(detailed.body.contains("sk-"))
        XCTAssertFalse(detailed.body.contains("example"))
        XCTAssertFalse(detailed.body.contains("never echo"))
        var config = BarkConfiguration(deviceKey: "demo-fixture", selfHosted: true, server: "https://user:pass@push.example.org/team", encrypted: true)
        config.prepareEncryption()
        let request = try detailed.request(config: config)
        XCTAssertEqual(request.url?.absoluteString, "https://push.example.org/team/push")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
        let raw = try XCTUnwrap(request.httpBody)
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("fixture-title"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: String])
        let iv = try XCTUnwrap(object["iv"])
        XCTAssertNotEqual(iv, config.iv)
        let ciphertext = try XCTUnwrap(Data(base64Encoded: object["ciphertext"] ?? ""))
        let sealed = try AES.GCM.SealedBox(nonce: .init(data: Data(iv.utf8)), ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
        let body = try AES.GCM.open(sealed, using: SymmetricKey(data: Data(config.key.utf8)))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: body) as? [String: String])?["body"], detailed.body)
        config.server = "http://push.example.org/"
        XCTAssertThrowsError(try detailed.request(config: config))
    }
}


extension UsageAlertsTests {
    func testDwellPreferencePreservesUntilDismissedAfterRelaunch() throws {
        let name = "IslandTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for (input, expected) in [(0.0, 0.0), (2, 2), (0.3, 1), (-9, 1), (600, 300)] {
            var pref = UsagePreferences()
            pref.dwellSeconds = input
            pref.persist(in: defaults)
            XCTAssertEqual(UsagePreferences.load(from: defaults).dwellSeconds, expected)
        }
    }
}
