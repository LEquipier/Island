import Foundation
import XCTest
@testable import IslandUsage

final class QuotaHealthTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func row(_ percent: Double, age: Double = 0, reset: Double = 3600, account: String = "work") -> UsageReading {
        UsageReading(provider:"codex",account:account,windows:[
            .init(label:"5h",usedPercent:percent,resetsAt:now.addingTimeInterval(reset))
        ], updatedAt:now.addingTimeInterval(-age))
    }

    func testReserveAndResetHorizon() {
        func level(_ percent: Double, rate: Double?, remaining: Double) -> QuotaHealth.Level {
            QuotaHealth(row(percent,reset:remaining).windows[0],sampled:now,rate:rate,now:now).level
        }
        XCTAssertEqual(level(40,rate:35,remaining:7200),.critical)
        XCTAssertEqual(level(40,rate:35,remaining:5400),.caution)
        XCTAssertEqual(level(40,rate:35,remaining:600),.normal)
        XCTAssertEqual(level(96,rate:nil,remaining:60),.critical)
        XCTAssertEqual(level(75,rate:nil,remaining:60),.caution)
        XCTAssertEqual(level(40,rate:nil,remaining:60),.normal)
    }

    func testRateRequiresComparableFreshSamples() {
        var pace = QuotaPace()
        let latest = row(42)
        let w = latest.windows[0]
        pace.observe([row(32,age:600)],at:now)
        pace.observe([latest],at:now)
        XCTAssertEqual(pace.rate(for:latest,window:w),60)
        let stale = QuotaHealth(w,sampled:now,rate:60,now:now.addingTimeInterval(1900))
        XCTAssertNil(stale.pointsPerHour)
        XCTAssertEqual(stale.level,.normal)
        pace.observe([row(5,age:-60)],at:now)
        XCTAssertNil(pace.rate(for:row(5,age:-60),window:row(5).windows[0]))
    }

    func testAccountAndCycleIsolation() {
        let latest = row(50)
        for old in [row(10,age:120,account:"other"), row(20,age:120,reset:50), row(10,age:5)] {
            var pace = QuotaPace()
            pace.observe([old],at:now)
            pace.observe([latest],at:now)
            XCTAssertNil(pace.rate(for:latest,window:latest.windows[0]))
        }
        var pace = QuotaPace()
        var earlier = row(10,age:600)
        earlier.windows.append(earlier.windows[0])
        pace.observe([earlier],at:now)
        pace.observe([latest],at:now)
        XCTAssertNil(pace.rate(for:latest,window:latest.windows[0]))
    }
}
