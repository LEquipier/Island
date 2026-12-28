import Foundation
import XCTest
@testable import IslandUsage

final class AdditionalProvidersTests: XCTestCase {
    typealias Object = [String:Any]
    private let now = Date(timeIntervalSince1970:1_800_000_000)

    private func source(_ kind: UsageSourceType) -> UsageSource {
        var source = UsageSource(kind:kind,name:"Fixture " + kind.rawValue)
        if kind == .cursorTeam { source.userID = "member@example.invalid" }
        if kind == .xai { source.userID = "team-fake-123" }
        if kind == .kimiWeb { source.server = "http://127.0.0.1:58627" }
        return source
    }

    func testFreshPreferencesShowRemainingWhileKeepingSavedPreference() throws {
        XCTAssertTrue(UsagePreferences().remaining)
        let name = "local.island.provider-tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:name))
        defer { defaults.removePersistentDomain(forName:name) }
        var prefs = UsagePreferences()
        prefs.remaining = false
        prefs.sources = UsageSourceType.allCases.filter(\.isAdditional).map(source)
        prefs.persist(in:defaults)
        let restored = UsagePreferences.load(from:defaults)
        XCTAssertFalse(restored.remaining)
        XCTAssertEqual(restored.sources,prefs.sources)
        XCTAssertEqual(restored.sources.count,8)
        for entry in restored.sources {
            XCTAssertTrue(entry.id.hasPrefix("custom."))
            XCTAssertNotNil(entry.kind.documentation)
        }
    }

    @MainActor func testIdentityChangeClearsOnlyItsPreviousReading() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = "local.island.usage-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:name))
        defer {
            defaults.removePersistentDomain(forName:name)
            try? FileManager.default.removeItem(at:dir)
        }
        let center = UsageCenter(root:dir,home:dir,defaults:defaults)
        let first = source(.glm), other = source(.zai)
        center.preferences.sources = [first,other]
        for entry in [first,other] {
            center.accept(.init(source:entry.id,reading:.init(provider:entry.id,windows:[.init(label:"5h",usedPercent:11)])),save:false)
        }
        XCTAssertNotNil(center.latest(first.id))
        center.forgetSourceSnapshot(first.id)
        XCTAssertNil(center.latest(first.id))
        XCTAssertNotNil(center.latest(other.id))
        var changed = first
        changed.kind = .cursorTeam
        changed.userID = "member@example.invalid"
        XCTAssertThrowsError(try center.saveSource(changed,token:""))
    }

    func testDestinationsAndAuthenticationArePinned() throws {
        let fixtures: [(UsageSourceType,String,String)] = [
            (.miniMax,"https://api.minimax.io/backend/account/token_plan/remains_percent","Bearer mock-123"),
            (.miniMaxCN,"https://api.minimax.cn/backend/account/token_plan/remains_percent","Bearer mock-123"),
            (.glm,"https://open.bigmodel.cn/api/monitor/usage/quota/limit","mock-123"),
            (.zai,"https://api.z.ai/api/monitor/usage/quota/limit","mock-123"),
            (.cursorTeam,"https://api.cursor.com/teams/spend","Basic " + Data("mock-123:".utf8).base64EncodedString()),
            (.xai,"https://management-api.x.ai/v1/billing/teams/team-fake-123/prepaid/balance","Bearer mock-123"),
            (.kimiWeb,"http://127.0.0.1:58627/api/v1/oauth/usage","Bearer mock-123")
        ]
        for (kind,url,auth) in fixtures {
            let entry = source(kind)
            try RemoteUsage.validate(entry)
            let request = try AdditionalProviders.request(entry,token:"mock-123")
            XCTAssertEqual(request.url?.absoluteString,url)
            XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),auth)
            XCTAssertEqual(request.httpMethod,kind == .cursorTeam ? "POST" : "GET")
            XCTAssertFalse(url.contains("mock-123"))
            XCTAssertFalse(String(decoding:try JSONEncoder().encode(entry),as:UTF8.self).contains("mock-123"))
            if kind == .cursorTeam {
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with:try XCTUnwrap(request.httpBody)) as? Object)
                XCTAssertEqual(body["searchTerm"] as? String,entry.userID)
                XCTAssertNil(body["startDate"])
                XCTAssertNil(body["endDate"])
            } else {
                XCTAssertNil(request.httpBody)
            }
            var tampered = entry
            tampered.server = "https://invalid.example"
            XCTAssertThrowsError(try AdditionalProviders.request(tampered,token:"mock-123"))
            for unsafe in ["","space key","a\nb","control\u{0}"] {
                XCTAssertThrowsError(try AdditionalProviders.request(entry,token:unsafe))
            }
        }
        XCTAssertThrowsError(try AdditionalProviders.request(source(.antigravityCLI),token:"mock-123"))
        XCTAssertFalse(UsageSourceType.antigravityCLI.requiresSecret)
    }

    func testLoopbackValidationBlocksCredentialForwarding() throws {
        var local = source(.kimiWeb)
        let config = UsageTransport.configuration(for:try AdditionalProviders.request(local,token:"mock"))
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertEqual(config.connectionProxyDictionary?["HTTPEnable"] as? Bool,false)
        XCTAssertEqual(config.connectionProxyDictionary?["SOCKSEnable"] as? Bool,false)
        for text in ["http://localhost:1234","http://127.0.0.1","http://127.0.0.1:0","https://127.0.0.1:3000",
                     "http://127.0.0.1:65536","http://127.0.0.1:1000/path","http://127.0.0.1:1000?token=x",
                     "http://127.0.0.1:1000@other.invalid","http://127.0.0.1.invalid:1000","http://127.0.0.1:1010\n"] {
            local.server = text
            XCTAssertThrowsError(try RemoteUsage.validate(local),text)
        }
        var team = source(.xai)
        team.userID = "../other"
        XCTAssertThrowsError(try RemoteUsage.validate(team))
        var member = source(.cursorTeam)
        member.userID = "partial"
        XCTAssertThrowsError(try RemoteUsage.validate(member))
    }

    func testDisabledSourcesNeverReachTheInjectedTransport() async throws {
        var entry = source(.miniMax)
        entry.enabled = false
        do {
            _ = try await AdditionalProviders.read(entry,token:"mock",home:URL(fileURLWithPath:"/tmp")) { _ in
                XCTFail("The source is disabled.")
                return [:]
            }
            XCTFail("Expected source validation failure.")
        } catch UsageFailure.invalid {}
    }

    func testMiniMaxPercentagesAndUnixMilliseconds() throws {
        let pool: Object = ["model_name":"general","current_interval_status":1,"current_interval_used_percent":"8.5%",
                            "current_interval_total_percent":"100%", "end_time":1_800_000_600_123,
                            "current_weekly_status":2,"current_weekly_used_percent":"100%",
                            "current_weekly_total_percent":"100%", "weekly_remains_time":1_200_000]
        let response: Object = ["base_resp":["status_code":0],"model_remains":[pool]]
        for kind in [UsageSourceType.miniMax,.miniMaxCN] {
            let result = try AdditionalProviders.decode(response,source:source(kind),now:now)
            XCTAssertEqual(result.windows.map(\.label),["5h","7d"])
            XCTAssertEqual(result.windows.map(\.usedPercent),[8.5,100])
            XCTAssertEqual(result.windows[0].resetsAt?.timeIntervalSince1970 ?? 0,1_800_000_600.123,accuracy:0.001)
            XCTAssertEqual(result.windows[1].resetsAt,now.addingTimeInterval(1200))
            XCTAssertEqual(result.validUntil,now.addingTimeInterval(900))
        }
    }

    func testMiniMaxUnlimitedMissingAndErrorStatus() throws {
        var pool: Object = ["model_name":"general","current_interval_status":3,"current_interval_used_percent":"100%",
                            "current_weekly_status":1,"current_weekly_used_percent":"42%"]
        let entry = source(.miniMaxCN)
        let response = try AdditionalProviders.decode(["base_resp":["status_code":0],"model_remains":[pool]],source:entry,now:now)
        XCTAssertEqual(response.windows.map(\.label),["7d"])
        XCTAssertEqual(response.windows.first?.percent(remaining:true),58)
        for status in [1003,1016] {
            XCTAssertThrowsError(try AdditionalProviders.decode(["base_resp":["status_code":status]],source:entry)) {
                XCTAssertEqual($0 as? UsageFailure,.auth)
            }
        }
        for malformed in [false,"101%","-1%","mismatch"] as [Any] {
            pool["current_weekly_used_percent"] = malformed
            XCTAssertThrowsError(try AdditionalProviders.decode(["base_resp":["status_code":0],"model_remains":[pool]],source:entry))
        }
        XCTAssertThrowsError(try AdditionalProviders.decode(["base_resp":["status_code":0],"model_remains":[]],source:entry))
    }

    func testGLMSelectorsDoNotGuessDifferentKindsOfLimits() async throws {
        let payload: Object = ["success":true,"data":["limits":[
            ["type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":43] as Object,
            ["type":"TOKENS_LIMIT","unit":6,"percentage":72] as Object,
            ["type":"TOKENS_LIMIT","unit":3,"number":2,"percentage":98] as Object,
            ["type":"TIME_LIMIT","unit":5,"number":1,"percentage":10,"currentValue":8,"usage":80] as Object,
            ["type":"unsupported","unit":6,"percentage":100] as Object
        ]]]
        for kind in [UsageSourceType.glm,.zai] {
            let entry = source(kind)
            let result = try await AdditionalProviders.read(entry,token:"example",home:URL(fileURLWithPath:"/tmp")) { request in
                XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"example")
                return payload
            }
            XCTAssertEqual(result.windows.map(\.usedPercent),[43,72,10])
            XCTAssertEqual(result.windows.map(\.label),["5h","7d","MCP"])
            XCTAssertEqual(result.windows[2].amount?.value,8)
            XCTAssertEqual(result.windows[2].amount?.limit,80)
            XCTAssertNil(result.windows[0].resetsAt)
        }
    }

    func testGLMOptionalResetAndTier() throws {
        let limits: [Object] = [
            ["type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":5,"nextResetTime":1_800_000_055_000],
            ["type":"TOKENS_LIMIT","unit":6,"number":2,"percentage":99],
            ["type":"TIME_LIMIT","unit":5,"number":1,"percentage":30,"remaining":70,"usage":100]
        ]
        let body: Object = ["code":200,"success":true,"data":["level":"lite","limits":limits] as Object]
        let reading = try AdditionalProviders.decode(body,source:source(.glm),now:now)
        XCTAssertEqual(reading.plan,"Coding Plan · Lite")
        XCTAssertEqual(reading.windows.map(\.label),["5h","MCP"])
        XCTAssertEqual(reading.windows[0].resetsAt,now.addingTimeInterval(55))
        XCTAssertEqual(reading.windows[1].amount?.value,30)
        XCTAssertThrowsError(try AdditionalProviders.decode(["code":401],source:source(.zai))) {
            XCTAssertEqual($0 as? UsageFailure,.auth)
        }
    }

    func testCursorTeamIsExactAndUsesCurrentCycle() throws {
        let member: Object = ["email":"Member@example.invalid","spendCents":1250.5,"effectivePerUserLimitDollars":50,
                              "autoPercentUsed":45,"apiPercentUsed":18,"includedPercentUsed":36,"overallSpendCents":9100]
        let extra: Object = ["email":"someone@example.invalid","spendCents":99999,"effectivePerUserLimitDollars":500]
        var body: Object = ["teamMemberSpend":[extra,member],"totalPages":1,
                            "period":["startDate":1_799_900_000_000,"endDate":1_800_100_000_000]]
        let cursor = source(.cursorTeam)
        let result = try AdditionalProviders.decode(body,source:cursor,now:now)
        XCTAssertEqual(result.windows.dropLast().map(\.usedPercent),[36,45,18])
        XCTAssertEqual(try XCTUnwrap(result.windows.last?.usedPercent),25.01,accuracy:0.0000001)
        XCTAssertEqual(result.windows.last?.amount?.value,Decimal(string:"12.505"))
        XCTAssertEqual(result.windows.last?.amount?.limit,50)
        XCTAssertEqual(result.windows.first?.resetsAt,now.addingTimeInterval(100_000))
        XCTAssertFalse(String(decoding:try JSONEncoder().encode(result),as:UTF8.self).contains("example.invalid"))
        body["teamMemberSpend"] = [member,member]
        XCTAssertThrowsError(try AdditionalProviders.decode(body,source:cursor,now:now))
        body["teamMemberSpend"] = [extra]
        XCTAssertThrowsError(try AdditionalProviders.decode(body,source:cursor,now:now))
        body["teamMemberSpend"] = [["email":cursor.userID,"spendCents":100,"effectivePerUserLimitDollars":0] as Object]
        XCTAssertThrowsError(try AdditionalProviders.decode(body,source:cursor,now:now))
    }

    func testXAIReflectsPrepaidCreditLedgerOnly() throws {
        let xai = source(.xai)
        let result = try AdditionalProviders.decode(["total":["val":"-1522"],"changes":[["amount":["val":"-9000"]]]],source:xai,now:now)
        XCTAssertEqual(result.balance?.value,Decimal(string:"15.22"))
        XCTAssertEqual(result.balance?.unit,"USD")
        XCTAssertTrue(result.windows.isEmpty)
        XCTAssertThrowsError(try AdditionalProviders.decode(["total":["val":"400"]],source:xai))
        XCTAssertThrowsError(try AdditionalProviders.decode(["total":["val":"unknown"]],source:xai))
    }

    func testKimiWebOptionalWindowsAndExtraUsage() throws {
        let quota: Object = ["usages":[
            "limit5h":["usedRatio":0.35,"resetAt":"2030-01-01T00:00:00.000Z"] as Object,
            "monthTotal":["usedRatio":0.9],"monthCode":["usedRatio":0.125]],
            "extraUsage":["balanceCents":1350,"totalCents":4000,"monthlyChargeLimitEnabled":true,
                          "monthlyChargeLimitCents":3000,"monthlyUsedCents":1500,"currency":"CNY"] as Object]
        let result = try AdditionalProviders.decode(["code":0,"data":["kind":"ok","quota":quota] as Object],
                                                    source:source(.kimiWeb),now:now)
        XCTAssertEqual(result.windows.map(\.usedPercent),[35,90,12.5,50])
        XCTAssertEqual(result.windows[0].durationMinutes,300)
        XCTAssertNotNil(result.windows[0].resetsAt)
        XCTAssertEqual(result.balance?.value,Decimal(string:"13.5"))
        XCTAssertEqual(result.balance?.limit,40)
        XCTAssertEqual(result.windows.last?.amount?.value,15)
        XCTAssertEqual(result.windows.last?.amount?.limit,30)
        XCTAssertFalse(result.windows.contains { $0.label == "7d" })
        XCTAssertThrowsError(try AdditionalProviders.decode(["code":0,"data":["kind":"error","status":401] as Object],source:source(.kimiWeb))) {
            XCTAssertEqual($0 as? UsageFailure,.auth)
        }
        let invalid: Object = ["usages":["limit5h":["usedRatio":50]],"extraUsage":NSNull()]
        XCTAssertThrowsError(try AdditionalProviders.decode(["code":0,"data":["kind":"ok","quota":invalid] as Object],source:source(.kimiWeb)))
    }

    func testAntigravityCommandUsesOnlyPublicUsageArguments() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("island-usage-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let fake = dir.appendingPathComponent("mock-agy")
        let fixture = #"""
        #!/bin/sh
        [ "$#" = 2 ] && [ "$1" = usage ] && [ "$2" = --json ] || exit 3
        printf '%s\n' '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Group","buckets":[{"id":"group-5h","window":"5h","remaining_fraction":0.72,"reset_time":"2030-01-01T00:00:00Z"},{"id":"group-weekly","window":"weekly","remaining_fraction":0.21,"reset_in_seconds":1248},{"id":"disabled","disabled":true,"remaining_fraction":0}]}],"buckets":[{"id":"group-5h","remaining_fraction":0.1},{"id":"extra","remaining_amount":42}]}}}'
        """#
        XCTAssertTrue(FileManager.default.createFile(atPath:fake.path,contents:Data(fixture.utf8),attributes:[.posixPermissions:0o700]))
        let cli = AntigravityQuotaCLI(home:dir,testExecutable:fake)
        let raw = try await cli.run()
        let result = try AdditionalProviders.decode(raw,source:source(.antigravityCLI),now:now)
        XCTAssertEqual(result.windows.map(\.durationMinutes),[300,10080])
        XCTAssertEqual(result.windows.map { $0.percent(remaining:true) },[72,21])
        XCTAssertEqual(result.windows[1].resetsAt,now.addingTimeInterval(1248))
        XCTAssertEqual(result.balance?.value,42)
        XCTAssertThrowsError(try AdditionalProviders.decode(["status":"FAILURE"],source:source(.antigravityCLI)))
        XCTAssertThrowsError(try AdditionalProviders.decode(["command":["name":"other","data":[:]] as Object],source:source(.antigravityCLI)))
    }
}
