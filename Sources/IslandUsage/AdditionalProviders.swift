import Darwin
import Foundation

extension UsageSourceType {
    var requiresSecret: Bool { self != .script && self != .antigravityCLI }
    var isAdditional: Bool { ![.script, .relay, .deepseek, .devin].contains(self) }

    var documentation: URL? {
        let url: String
        switch self {
        case .deepseek: url = "https://api-docs.deepseek.com/api/get-user-balance/"
        case .miniMax: url = "https://platform.minimax.io/docs/m-plan/usage-rules"
        case .miniMaxCN: url = "https://platform.minimax.cn/docs/m-plan/usage-rules"
        case .glm, .zai: url = "https://github.com/zai-org/ZCode/blob/main/docs/bigmodel-coding-plan-usage-quota.md"
        case .cursorTeam: url = "https://cursor.com/docs/account/teams/admin-api"
        case .xai: url = "https://docs.grok.com/developers/rest-api-reference/management/billing"
        case .kimiWeb: url = "https://www.kimi.com/code/docs/en/kimi-code-cli/reference/kimi-command"
        case .antigravityCLI: url = "https://antigravity.google/docs/cli/commands/usage/"
        default: return nil
        }
        return URL(string: url)
    }

    var credentialTitle: String {
        switch self {
        case .miniMax, .miniMaxCN: return uText("订阅 Key", "Plan key")
        case .kimiWeb: return uText("本地访问令牌","Local bearer token")
        case .cursorTeam: return uText("团队管理密钥", "Team admin key")
        case .xai: return uText("管理密钥", "Management key")
        case .glm, .zai: return uText("编程套餐密钥", "Coding Plan key")
        case .deepseek: return uText("API 密钥", "API key")
        default: return uText("访问令牌", "Access token")
        }
    }

    var providerNote: String {
        switch self {
        case .miniMax, .miniMaxCN:
            let host = self == .miniMax ? "api.minimax.io" : "api.minimax.cn"
            return uText("使用 \(host) 的 M Plan 或 Token Plan 订阅 Key 查询 5 小时和每周额度。无限制的窗口会隐藏。普通按量计费密钥不适用。",
                         "Use the M Plan or Token Plan key for \(host) to read 5-hour and weekly limits. Unlimited windows are hidden. Metered API keys do not apply.")
        case .glm, .zai:
            let host = self == .glm ? "open.bigmodel.cn" : "api.z.ai"
            return uText("使用 \(host) 的 Coding Plan 密钥查询 5 小时、周和 MCP 额度。只显示账号实际返回的窗口。",
                         "Use the Coding Plan key for \(host). Shows reported 5-hour, weekly and MCP quotas.")
        case .cursorTeam:
            return uText("需要 Cursor 或 Grok Build 团队管理密钥。在 api.cursor.com 查询当前账期，只显示邮箱完全匹配成员的用量。团队数据可能包含多个产品。",
                         "Requires a Cursor or Grok Build team admin key. Reads the current cycle from api.cursor.com and matches one exact member email. Spend may cover multiple products.")
        case .xai:
            return uText("使用具备账单读取权限的 xAI 管理密钥，在 management-api.x.ai 查询团队预付 API 余额。个人 Grok 订阅额度请在客户端查看。",
                         "Use an xAI management key with billing read access. Reads team prepaid API credits from management-api.x.ai. Check personal Grok plan limits in the client.")
        case .kimiWeb:
            return uText("先在终端运行 kimi web --json，填入 origin 和 token。仅连接 127.0.0.1，读取当前登录账号的额度。令牌可访问本地服务，请勿外发。服务重启后请更新令牌。",
                         "Run kimi web --json and enter origin and token. Only 127.0.0.1 is supported. This token grants local server access. Keep it private and replace it after a restart.")
        case .antigravityCLI:
            return uText("由本机已登录的 Antigravity CLI 运行 agy usage --json。仅获取模型组剩余额度和重置时间。Island 不读取登录令牌。Gemini API Key 登录不支持此命令。",
                         "Run agy usage --json through the signed-in Antigravity CLI to read remaining quotas and reset times. Island does not access login tokens. Gemini API key sessions are unsupported.")
        default: return ""
        }
    }
}

/// Every service is opt-in and pinned to its documented origin. No automatic
/// regional retries. A failed request never forwards a key to a second host.
enum AdditionalProviders {
    typealias Object = [String:Any]
    typealias Fetch = (URLRequest) async throws -> Object

    static func validate(_ source: UsageSource) throws {
        if source.kind == .kimiWeb {
            guard source.userID.isEmpty,
                  source.server.range(of:#"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/?\z"#,options:.regularExpression) != nil,
                  let port = URLComponents(string:source.server)?.port, (1...65535).contains(port)
            else { throw UsageFailure.invalid }
            return
        }
        guard source.server.isEmpty else { throw UsageFailure.invalid }
        switch source.kind {
        case .miniMax, .miniMaxCN, .glm, .zai, .antigravityCLI:
            guard source.userID.isEmpty else { throw UsageFailure.invalid }
        case .cursorTeam:
            guard source.userID.utf8.count <= 254,
                  source.userID.range(of: #"^[A-Za-z0-9.!#$%&'*+/=?^_{}|~-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z"#,
                                      options: .regularExpression) != nil else { throw UsageFailure.invalid }
        case .xai:
            guard source.userID.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,127}\z"#,
                                      options:.regularExpression) != nil else { throw UsageFailure.invalid }
        default: throw UsageFailure.invalid
        }
    }

    static func validateToken(_ token: String, kind: UsageSourceType) throws {
        guard !token.isEmpty, token.utf8.count <= 8192, token.utf8.allSatisfy({ (33...126).contains($0) }),
              kind != .cursorTeam || !token.contains(":") else { throw UsageFailure.auth }
    }

    static func request(_ source: UsageSource, token: String) throws -> URLRequest {
        try validate(source)
        try validateToken(token,kind:source.kind)
        let address: String, auth: String
        var body: Data?
        switch source.kind {
        case .miniMax, .miniMaxCN:
            let host = source.kind == .miniMax ? "api.minimax.io" : "api.minimax.cn"
            address = "https://" + host + "/backend/account/token_plan/remains_percent"
            auth = "Bearer " + token
        case .glm, .zai:
            let host = source.kind == .glm ? "open.bigmodel.cn" : "api.z.ai"
            address = "https://" + host + "/api/monitor/usage/quota/limit"
            // This endpoint takes the raw Coding Plan API key.
            auth = token
        case .cursorTeam:
            address = "https://api.cursor.com/teams/spend"
            auth = "Basic " + Data((token + ":").utf8).base64EncodedString()
            body = try JSONSerialization.data(withJSONObject:["searchTerm":source.userID,"page":1,"pageSize":10])
        case .kimiWeb:
            guard let port = URLComponents(string:source.server)?.port else { throw UsageFailure.invalid }
            address = "http://127.0.0.1:\(port)/api/v1/oauth/usage"
            auth = "Bearer " + token
        case .xai:
            address = "https://management-api.x.ai/v1/billing/teams/" + source.userID + "/prepaid/balance"
            auth = "Bearer " + token
        default: throw UsageFailure.invalid
        }
        guard let url = URL(string:address) else { throw UsageFailure.invalid }
        var request = URLRequest(url:url)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue(auth,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        if let body {
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            request.httpBody = body
        }
        return request
    }

    static func read(_ source: UsageSource, token: String, home: URL,
                     fetch: Fetch = { try await UsageTransport.shared.json($0) }) async throws -> UsageReading {
        guard source.enabled else { throw UsageFailure.invalid }
        try validate(source)
        try Task.checkCancellation()
        let data: Object
        if source.kind == .antigravityCLI {
            data = try await AntigravityQuotaCLI(home:home).run()
        } else {
            data = try await fetch(request(source,token:token))
        }
        try Task.checkCancellation()
        return try decode(data,source:source)
    }

    static func decode(_ data: Object, source: UsageSource, now: Date = Date()) throws -> UsageReading {
        var windows: [UsageWindow] = []
        var balances: [UsageAmount] = []
        let plan: String
        switch source.kind {
        case .miniMax, .miniMaxCN:
            windows = try miniMax(data,now:now)
            plan = "M Plan / Token Plan"
        case .glm, .zai:
            windows = try glm(data,now:now)
            let tier = ((data["data"] as? Object ?? data)["level"] as? String)?.lowercased() ?? ""
            plan = ["lite","pro","max"].contains(tier) ? "Coding Plan · " + tier.capitalized : "Coding Plan"
        case .cursorTeam:
            windows = try cursor(data,member:source.userID,now:now)
            plan = uText("团队当前账期","Current team cycle")
        case .kimiWeb:
            (windows,balances) = try kimi(data,now:now)
            plan = "Kimi Code"
        case .xai:
            balances = [try xai(data)]
            plan = uText("团队 API 预付余额","Team prepaid API balance")
        case .antigravityCLI:
            (windows,balances) = try antigravity(data,now:now)
            plan = "Antigravity CLI"
        default: throw UsageFailure.invalid
        }
        guard !windows.isEmpty || !balances.isEmpty else { throw UsageFailure.invalid }
        // UsageCenter expires windows independently. Keep weekly limits and
        // balances available when the shorter window resets.
        let interval = min(1440,max(0,source.refreshMinutes ?? 5))
        let age = interval == 0 ? 24 * 3600 : max(15,interval * 3) * 60
        let expiry = now.addingTimeInterval(TimeInterval(age))
        var reading = UsageReading(provider:source.id,name:source.name,plan:plan,windows:windows,
                                   balances:balances,updatedAt:now,validUntil:expiry)
        if source.kind == .antigravityCLI { reading.origin = "agy-cli" }
        return reading
    }

    private static func number(_ value: Any?) -> Double? {
        guard let d = ProviderDecoder.decimal(value) else { return nil }
        let result = NSDecimalNumber(decimal:d).doubleValue
        return result.isFinite ? result : nil
    }

    private static func percent(_ raw: Any?) -> Double? {
        let clean: Any?
        if let text = raw as? String, text.last == "%" { clean = String(text.dropLast()) }
        else { clean = raw }
        guard let value = number(clean), (0...100).contains(value) else { return nil }
        return value
    }

    private static func resetMS(_ value: Any?, remaining: Any? = nil, now: Date) -> Date? {
        if let time = number(value), (100_000_000_000...253_402_300_799_000).contains(time) {
            return Date(timeIntervalSince1970:time / 1000)
        }
        if let duration = number(remaining), duration > 0, duration <= 31 * 86_400_000 {
            return now.addingTimeInterval(duration/1000)
        }
        return nil
    }

    private static func miniMax(_ raw: Object, now: Date) throws -> [UsageWindow] {
        guard let status = raw["base_resp"] as? Object, let code = number(status["status_code"]) else { throw UsageFailure.invalid }
        if code == 1003 || code == 1016 { throw UsageFailure.auth }
        guard code == 0 else { throw UsageFailure.server }
        let pools = (raw["model_remains"] as? [Object] ?? []).filter { $0["model_name"] as? String == "general" }
        guard pools.count == 1, let pool = pools.first else { throw UsageFailure.invalid }
        var result = [UsageWindow]()
        for (prefix,label,clock) in [("current_interval_","5h",""),("current_weekly_","7d","weekly_")] {
            guard let state = number(pool[prefix+"status"]) else { continue }
            if state == 3 { continue }
            guard state == 1 || state == 2 else { throw UsageFailure.invalid }
            if let total = pool[prefix+"total_percent"], percent(total) != 100 { throw UsageFailure.invalid }
            guard let used = percent(pool[prefix+"used_percent"]) else { throw UsageFailure.invalid }
            let end = resetMS(pool[clock+"end_time"],remaining:pool[clock+"remains_time"],now:now)
            if let end, end <= now { continue }
            result.append(UsageWindow(label:label,usedPercent:state == 2 ? 100 : used,resetsAt:end))
        }
        return result
    }

    private static func glm(_ response: Object, now: Date) throws -> [UsageWindow] {
        if let code = number(response["code"]) {
            if code == 401 || code == 403 { throw UsageFailure.auth }
            if code != 200 && code != 0 { throw UsageFailure.server }
        }
        if response["success"] as? Bool == false { throw UsageFailure.server }
        let data = response["data"] as? Object ?? response
        guard let limits = data["limits"] as? [Object] else { throw UsageFailure.invalid }
        var mapped: [String:UsageWindow] = [:]
        for limit in limits {
            let kind = limit["type"] as? String
            let unit = number(limit["unit"])
            let size = number(limit["number"])
            let label: String
            if kind == "TOKENS_LIMIT" && unit == 3 && size == 5 { label = "5h" }
            else if kind == "TOKENS_LIMIT" && unit == 6 && (size == nil || size == 1) { label = "7d" }
            else if kind == "TIME_LIMIT" && unit == 5 && size == 1 { label = "MCP" }
            else { continue }
            guard mapped[label] == nil, let used = percent(limit["percentage"]) else { throw UsageFailure.invalid }
            var amount: UsageAmount?
            if label == "MCP", let total = ProviderDecoder.decimal(limit["usage"]), total > 0 {
                let count = ProviderDecoder.decimal(limit["currentValue"]) ?? ProviderDecoder.decimal(limit["remaining"]).map { total - $0 }
                if let count, count >= 0 { amount = .init(value:count,limit:total,unit:uText("次","calls")) }
            }
            let end = resetMS(limit["nextResetTime"],now:now)
            if let end, end <= now { continue }
            mapped[label] = UsageWindow(label:label,usedPercent:used,resetsAt:end,durationMinutes:label == "MCP" ? 43_200 : nil,amount:amount)
        }
        return ["5h","7d","MCP"].compactMap { mapped[$0] }
    }

    private static func cursor(_ response: Object, member: String, now: Date) throws -> [UsageWindow] {
        guard !member.isEmpty, (number(response["totalPages"]) ?? 1) <= 1,
              let items = response["teamMemberSpend"] as? [Object] else { throw UsageFailure.invalid }
        let matches = items.filter { ($0["email"] as? String)?.lowercased() == member.lowercased() }
        guard matches.count == 1, let person = matches.first else { throw UsageFailure.invalid }
        let period = response["period"] as? Object
        let start = resetMS(period?["startDate"],now:now)
        let end = resetMS(period?["endDate"],now:now)
        if let start, start > now { throw UsageFailure.invalid }
        if let end, end <= now { throw UsageFailure.invalid }
        let minutes: Int? = {
            guard let start, let end, end > start else { return nil }
            return Int(end.timeIntervalSince(start) / 60)
        }()
        var windows = [UsageWindow]()
        let labels = [
            ("includedPercentUsed", uText("套餐内","Included")),
            ("autoPercentUsed", "Auto"), ("apiPercentUsed", "API"),
            ("totalPercentUsed", uText("总额度","Total"))
        ]
        for (key,title) in labels {
            guard let used = percent(person[key]) else { continue }
            windows.append(.init(label:title,usedPercent:used,resetsAt:end,durationMinutes:minutes))
        }
        if let cents = ProviderDecoder.decimal(person["spendCents"]), cents >= 0,
           let limit = ProviderDecoder.decimal(person["effectivePerUserLimitDollars"]), limit > 0 {
            let amount = cents / 100
            let percentage = NSDecimalNumber(decimal:cents / limit).doubleValue
            guard percentage.isFinite else { throw UsageFailure.invalid }
            windows.append(.init(label:uText("按需消费","On demand"),usedPercent:percentage,resetsAt:end,
                                 durationMinutes:minutes,amount:.init(value:amount,limit:limit,unit:"USD",isCurrency:true)))
        }
        return windows
    }

    private static func kimi(_ response: Object, now: Date) throws -> ([UsageWindow],[UsageAmount]) {
        guard number(response["code"]) == 0, let data = response["data"] as? Object else { throw UsageFailure.invalid }
        if data["kind"] as? String == "error" {
            if let status = number(data["status"]), status == 401 || status == 403 { throw UsageFailure.auth }
            throw UsageFailure.server
        }
        guard data["kind"] as? String == "ok", let quota = data["quota"] as? Object,
              let usage = quota["usages"] as? Object else { throw UsageFailure.invalid }
        let fields = [("limit5h","5h",300),("limit7d","7d",10_080),
                      ("monthTotal",uText("月度总额度","Monthly total"),43_200),
                      ("monthCode",uText("编程月额度","Monthly code"),43_200)]
        var windows = [UsageWindow]()
        var balances = [UsageAmount]()
        for (key,label,duration) in fields {
            guard let field = usage[key] as? Object else { continue }
            guard let ratio = number(field["usedRatio"]), (0...1).contains(ratio) else { throw UsageFailure.invalid }
            let end = Dates.decode(field["resetAt"])
            if let end, end <= now { continue }
            windows.append(.init(label:label,usedPercent:ratio * 100,resetsAt:end,durationMinutes:duration))
        }
        if let extra = quota["extraUsage"] as? Object, let currency = extra["currency"] as? String,
           currency.range(of:#"^[A-Z]{3}\z"#,options:.regularExpression) != nil {
            if let balance = ProviderDecoder.decimal(extra["balanceCents"]) {
                let limit = ProviderDecoder.decimal(extra["totalCents"]).flatMap { $0 > 0 ? $0 / 100 : nil }
                balances.append(.init(value:balance/100,limit:limit,unit:currency,isCurrency:true))
            }
            if extra["monthlyChargeLimitEnabled"] as? Bool == true,
               let used = ProviderDecoder.decimal(extra["monthlyUsedCents"]), used >= 0,
               let limit = ProviderDecoder.decimal(extra["monthlyChargeLimitCents"]), limit > 0 {
                let percent = NSDecimalNumber(decimal:used / limit * 100).doubleValue
                guard percent.isFinite else { throw UsageFailure.invalid }
                windows.append(.init(label:uText("额外消费","Extra spend"),usedPercent:percent,durationMinutes:43_200,
                                     amount:.init(value:used/100,limit:limit/100,unit:currency,isCurrency:true)))
            }
        }
        return (windows,balances)
    }

    private static func xai(_ response: Object) throws -> UsageAmount {
        guard let total = response["total"] as? Object, let cents = ProviderDecoder.decimal(total["val"]),
              cents <= 0 else { throw UsageFailure.invalid }
        // xAI records prepaid purchases as negative ledger cents. Never turn
        // an unexpected positive debit into available credit by taking abs().
        return .init(value:-cents/100,unit:"USD",isCurrency:true)
    }

    static func antigravity(_ response: Object, now: Date, anonymous: Bool = false) throws -> ([UsageWindow],[UsageAmount]) {
        if let status = response["status"] as? String, status.uppercased() != "SUCCESS" { throw UsageFailure.invalid }
        guard let command = response["command"] as? Object, command["name"] as? String == "usage",
              let data = command["data"] as? Object else { throw UsageFailure.invalid }
        var groups = data["groups"] as? [Object] ?? []
        if let buckets = data["buckets"] as? [Object] { groups.append(["buckets": buckets]) }

        // The CLI can return the same bucket in the group and flattened lists.
        // A disabled bucket stays disabled even when its second copy omits the flag.
        var disabled: Set<String> = []
        var entries: [(name: String, id: String, value: Object)] = []
        for group in groups.prefix(32) {
            let name = String((group["name"] as? String ?? "").prefix(42))
            for entry in (group["buckets"] as? [Object] ?? []).prefix(64) {
                guard let id = entry["id"] as? String, !id.isEmpty, id.count <= 100 else { continue }
                if group["disabled"] as? Bool == true || entry["disabled"] as? Bool == true {
                    disabled.insert(id)
                } else {
                    entries.append((name, id, entry))
                }
            }
        }

        var ids = Set<String>()
        var limits: [UsageWindow] = []
        var counters: [UsageAmount] = []
        for (name, id, entry) in entries where !disabled.contains(id) && !ids.contains(id) {
            let span = String((entry["window"] as? String ?? "").prefix(32))
            let known = AntigravityUsage.knownWindows[id]
            let lower = (id + " " + span).lowercased()
            let duration = known?.minutes ?? (lower.contains("weekly") || lower.contains("7d") ? 10080 :
                (lower.contains("5h") || lower.contains("5-hour") ? 300 : nil))
            let label: String
            if let known {
                label = known.label
            } else if anonymous {
                // Unknown groups can carry user-supplied names. Only emit a
                // local ordinal and a recognized time span for these groups.
                label = "#" + String(ids.count + 1) + (duration.map { " " + UsageWindow.shortLabel(minutes: $0) } ?? "")
            } else {
                let title = [name,span].filter { !$0.isEmpty }.joined(separator:" ")
                label = (title.isEmpty ? id : title).components(separatedBy:.controlCharacters).joined()
            }
            var end = Dates.decode(entry["reset_time"])
            if end == nil, let seconds = number(entry["reset_in_seconds"]), seconds > 0, seconds <= 31 * 86400 {
                end = now.addingTimeInterval(seconds)
            }
            if let end, end <= now { continue }
            if let remaining = ProviderDecoder.decimal(entry["remaining_fraction"]), (0...1).contains(remaining), limits.count < 16 {
                let used = NSDecimalNumber(decimal: (1 - remaining) * 100).doubleValue
                var window = UsageWindow(label: label, usedPercent: used, resetsAt: end, durationMinutes: duration)
                window.observedAt = now
                limits.append(window)
            } else if let count = ProviderDecoder.decimal(entry["remaining_amount"]), count >= 0, counters.count < 8 {
                counters.append(.init(value: count, unit: label))
            } else { continue }
            ids.insert(id)
        }
        return (AntigravityUsage.ordered(limits), counters)
    }
}

/// An explicitly configured source may use the normal installation locations.
/// The separate manual fallback accepts only the user's .local/bin/agy.
struct AntigravityQuotaCLI: Sendable {
    let home: URL
    private let testExecutable: URL?
    private let localOnly: Bool

    init(home: URL, testExecutable: URL? = nil, localOnly: Bool = false) {
        self.home = home
        self.testExecutable = testExecutable
        self.localOnly = localOnly
    }

    static func localExecutable(in home: URL) -> URL? {
        checkedExecutable(home.appendingPathComponent(".local/bin/agy"))
    }

    private static func checkedExecutable(_ file: URL) -> URL? {
        let path = file.resolvingSymlinksInPath()
        var info = stat()
        guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o002 == 0,
              info.st_uid == geteuid() || info.st_uid == 0,
              FileManager.default.isExecutableFile(atPath: path.path) else { return nil }
        return path
    }

    private func executable() throws -> URL {
        if localOnly {
            guard let cli = Self.localExecutable(in: home) else { throw UsageFailure.unknown }
            return cli
        }
        let current = FileManager.default.homeDirectoryForCurrentUser
        let options: [URL]
        if current.standardizedFileURL.path == home.standardizedFileURL.path {
            options = [home.appendingPathComponent(".local/bin/agy"),
                       URL(fileURLWithPath:"/opt/homebrew/bin/agy"),URL(fileURLWithPath:"/usr/local/bin/agy")]
        } else if let testExecutable, testExecutable.standardizedFileURL.path.hasPrefix(home.standardizedFileURL.path + "/") {
            options = [testExecutable]
        } else { throw UsageFailure.unknown }
        for file in options {
            if let path = Self.checkedExecutable(file) { return path }
        }
        throw UsageFailure.unknown
    }

    func run() async throws -> [String:Any] {
        let worker = Task.detached(priority:.utility) { try read() }
        let data = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        guard let value = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw UsageFailure.invalid }
        return value
    }

    private func read() throws -> Data {
        try Task.checkCancellation()
        let cli = try executable()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("island-usage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:temp) }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = cli
        process.arguments = ["usage","--json"]
        process.environment = ["HOME":home.path,"TMPDIR":temp.path,"LANG":"en_US.UTF-8",
                               "PATH":"/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
                               "NO_COLOR":"1"]
        process.currentDirectoryURL = temp
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value:0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd,F_SETFL,O_NONBLOCK) != -1 else { throw UsageFailure.unknown }
        var data = Data()
        var bytes = [UInt8](repeating:0,count:16384)
        let deadline = ProcessInfo.processInfo.systemUptime + 25
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            var info = pollfd(fd:fd,events:Int16(POLLIN),revents:0)
            let result = poll(&info,1,100)
            if result == 0 || result < 0 && errno == EINTR { continue }
            guard result > 0 else { throw UsageFailure.network }
            let n = Darwin.read(fd,&bytes,bytes.count)
            if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            guard n >= 0, data.count + n <= 1_048_576 else { throw UsageFailure.invalid }
            if n == 0 {
                guard done.wait(timeout:.now() + 2) == .success, process.terminationStatus == 0 else { throw UsageFailure.unknown }
                return data
            }
            data.append(bytes,count:n)
        }
        throw UsageFailure.network
    }
}
