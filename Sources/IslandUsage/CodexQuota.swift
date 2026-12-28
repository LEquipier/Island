import Foundation
import Darwin

/// Talks only to a user-enabled, locally installed Codex app-server. All login state remains inside Codex.
struct CodexQuota {
    typealias Object = [String: Any]
    struct Snapshot: Sendable {
        var reading: UsageReading
        var fingerprint: String
        var firstCreditID: String?
        var lastRedemption: String?
        var loginEmail: String? = nil
    }
    struct Redemption: Sendable {
        let account: String
        let creditID: String
        let key: String
    }
    enum Error: Swift.Error {
        case notInstalled, unavailable, unauthorized, changedAccount, noCredit, noUsage, timeout
        var text: String {
            switch self {
            case .notInstalled: return uText("未找到 Codex CLI。", "Codex CLI not found.")
            case .unavailable: return uText("无法通过 Codex 读取用量。", "Could not read limits from Codex.")
            case .unauthorized: return uText("请先在 Codex CLI 中登录。", "Sign in to Codex CLI first.")
            case .changedAccount: return uText("当前账号已变化，请确认后重试。", "The current account changed. Check it and retry.")
            case .noCredit: return uText("没有可用重置卡。", "No reset credit is available.")
            case .noUsage: return uText("目前没有需要重置的额度。", "No eligible limit to reset.")
            case .timeout: return uText("Codex 查询超时。", "Codex did not respond in time.")
            }
        }
    }

    let home: URL
    private let executable: URL?
    init(home: URL, testExecutable: URL? = nil) {
        self.home = home
        executable = testExecutable ?? Self.locate(home)
    }

    static func locate(_ home: URL) -> URL? {
        let fm = FileManager.default
        let paths = [
            home.appendingPathComponent(".local/bin/codex"),
            home.appendingPathComponent(".codex/packages/standalone/current/bin/codex"),
            URL(fileURLWithPath: "/Applications/Codex.app/Contents/Resources/codex"),
            URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
            URL(fileURLWithPath: "/usr/local/bin/codex")
        ]
        return paths.first { url in
            let path = url.resolvingSymlinksInPath()
            guard fm.isExecutableFile(atPath: path.path),
                  let attributes = try? fm.attributesOfItem(atPath: path.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let owner = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value,
                  owner == 0 || owner == getuid(),
                  let mode = (attributes[.posixPermissions] as? NSNumber)?.uint32Value,
                  mode & 0o002 == 0 else { return false }
            return true
        }
    }

    static func snapshot(account: Object, limits: Object, now: Date) throws -> Snapshot {
        guard let profile = account["account"] as? Object else { throw Error.unauthorized }
        let accountID = (profile["accountId"] ?? profile["chatgptAccountId"]) as? String
        let stable = accountID ?? profile["email"] as? String ?? ""
        let fingerprint = stable.isEmpty ? "" : localID(stable.lowercased(), count: 16)
        let label = accountID.map { "ID · " + localID($0, count: 4) } ?? (stable.isEmpty ? "CLI" : "CLI · " + String(fingerprint.prefix(8)))
        guard var reading = ProviderDecoder.codex(limits, account: label, now: now) else { throw Error.unavailable }
        if reading.plan.isEmpty { reading.plan = profile["planType"] as? String ?? "" }
        let rows = (limits["rateLimitResetCredits"] as? Object)?["credits"] as? [Object] ?? []
        let available = rows.filter {
            ($0["status"] as? String) == "available" &&
            ($0["resetType"] as? String ?? "codexRateLimits") == "codexRateLimits" &&
            (Dates.decode($0["expiresAt"]) ?? .distantFuture) > now
        }.sorted { (Dates.decode($0["expiresAt"]) ?? .distantFuture) < (Dates.decode($1["expiresAt"]) ?? .distantFuture) }
        let id = available.first?["id"] as? String
        return Snapshot(reading: reading, fingerprint: fingerprint, firstCreditID: id, lastRedemption: nil, loginEmail: QuotaAccounts.email(profile["email"] as? String))
    }

    static func eligible(_ snapshot: Snapshot, preferences p: UsagePreferences, now: Date) -> Bool {
        guard p.tracks("codex"), p.localCodexRefresh, p.codexResetAutoUse,
              !snapshot.fingerprint.isEmpty, p.codexResetAuthorizedID == snapshot.fingerprint,
              let id = snapshot.firstCreditID, !id.isEmpty, (snapshot.reading.resetCards?.count ?? 0) > 0,
              snapshot.reading.windows.contains(where: { $0.usedPercent >= 1 }),
              (now.timeIntervalSince(snapshot.reading.updatedAt) < 120) else { return false }
        let weekHigh = snapshot.reading.windows.contains {
            $0.durationMinutes == 10_080 && $0.usedPercent >= Double(max(1, p.autoUseWeeklyPercent))
        }
        let expiresSoon = snapshot.reading.resetCards?.earliestExpiry.map {
            let remaining = $0.timeIntervalSince(now)
            return remaining > 0 && remaining <= Double(p.autoUseExpiryMinutes) * 60
        } ?? false
        return weekHigh || expiresSoon
    }

    func query(redeem: Redemption? = nil, automatic: UsagePreferences? = nil, route: QuotaAccounts.Route? = nil) throws -> Snapshot {
        if let route {
            guard redeem == nil, automatic == nil,
                route.directory.resolvingSymlinksInPath().path == route.directory.path,
                FileManager.default.fileExists(atPath: route.directory.appendingPathComponent("config.toml").path)
            else { throw Error.changedAccount }
        }
        guard let executable else { throw Error.notInstalled }
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = ["app-server"]
        let input = Pipe()
        // A Codex process can close stdin before replying. Keep a broken pipe local to this request.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = home
        process.environment = [
            "HOME": home.path, "CODEX_HOME": route?.directory.path ?? home.appendingPathComponent(".codex").path,
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8", "TMPDIR": FileManager.default.temporaryDirectory.path, "USER": NSUserName()
        ]
        try process.run()
        let deadline = Date().addingTimeInterval(18)
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 18, execute: watchdog)
        defer {
            watchdog.cancel()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
        }
        var buffer = Data()
        func send(_ request: Object) throws {
            try Task.checkCancellation()
            guard process.isRunning else { throw Error.unavailable }
            let encoded = try JSONSerialization.data(withJSONObject: request)
            try input.fileHandleForWriting.write(contentsOf: encoded + Data([10]))
        }
        func request(_ method: String, _ id: Int, _ params: Object? = nil) throws -> Object {
            var object: Object = ["id": id, "method": method]
            if let params { object["params"] = params }
            try send(object)
            while Date() < deadline {
                try Task.checkCancellation()
                if let newline = buffer.firstIndex(of: 10) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard let message = try? JSONSerialization.jsonObject(with: line) as? Object, message["id"] as? Int == id else { continue }
                    guard let result = message["result"] as? Object else { throw Error.unavailable }
                    return result
                }
                let bytes = output.fileHandleForReading.availableData
                guard !bytes.isEmpty, buffer.count + bytes.count <= 1_048_576 else {
                    throw Date() >= deadline ? Error.timeout : Error.unavailable
                }
                buffer.append(bytes)
            }
            throw Error.timeout
        }

        _ = try request("initialize", 1, ["clientInfo": ["name": "island_usage", "title": "Island Usage", "version": "1.0"],
                                           "capabilities": ["experimentalApi": true]])
        try send(["method": "initialized", "params": [:] as Object])
        let account = try request("account/read", 2, ["refreshToken": false])
        if let route {
            guard let profile=account["account"] as? Object,
                  (profile["email"] as? String)?.lowercased()==route.email.lowercased(),
                  ((profile["accountId"] ?? profile["chatgptAccountId"]) as? String).map({$0==route.accountID}) ?? true
            else { throw Error.changedAccount }
        }
        let limits = try request("account/rateLimits/read", 3)
        let initial = try Self.snapshot(account: account, limits: limits, now: .now)
        guard let redeem else { return initial }
        guard !initial.fingerprint.isEmpty, initial.fingerprint == redeem.account else { throw Error.changedAccount }
        guard !redeem.creditID.isEmpty, initial.firstCreditID == redeem.creditID,
              (initial.reading.resetCards?.count ?? 0) > 0 else { throw Error.noCredit }
        if let automatic, !Self.eligible(initial, preferences: automatic, now: .now) { throw Error.noUsage }
        let result = try request("account/rateLimitResetCredit/consume", 4, ["idempotencyKey": redeem.key, "creditId": redeem.creditID])
        let outcome = result["outcome"] as? String
        switch outcome {
        case "reset", "alreadyRedeemed": break
        case "nothingToReset": throw Error.noUsage
        case "noCredit": throw Error.noCredit
        default: throw Error.unavailable
        }
        let refreshed = try request("account/rateLimits/read", 5)
        var current = try Self.snapshot(account: account, limits: refreshed, now: .now)
        current.lastRedemption = outcome
        return current
    }
}

extension UsageCenter {
    func refreshCodex(manual: Bool = false, redemption: CodexQuota.Redemption? = nil, automatically: Bool = false, allowAutoUse: Bool = true) {
        guard running, !isPreview, preferences.tracks("codex"), preferences.localCodexRefresh, sourceTasks["codex"] == nil else { return }
        guard manual || Date() >= (sourceRefresh["codex"] ?? .distantPast) else { return }
        let client = CodexQuota(home: home)
        let options = automatically ? preferences : nil
        networkBusy.insert("codex")
        codexStatus = ""
        sourceTasks["codex"] = Task { [weak self] in
            let task = Task.detached(priority: .utility) { try client.query(redeem: redemption, automatic: options) }
            let result = await withTaskCancellationHandler(operation: { await task.result }, onCancel: { task.cancel() })
            // A cancelled task may return after the user has already reconnected.
            guard let self, !Task.isCancelled else { return }
            self.sourceTasks.removeValue(forKey: "codex")
            self.networkBusy.remove("codex")
            guard self.running, self.preferences.localCodexRefresh else { return }
            self.sourceRefresh["codex"] = Date().addingTimeInterval(300)
            switch result {
            case .success(let snapshot):
                if self.codexRefreshError != nil { self.codexRefreshError = nil }
                self.codexSnapshot = snapshot
                let reading = snapshot.reading
                self.accept(.init(source: "codex", reading: reading))
                if snapshot.lastRedemption != nil {
                    self.codexStatus = uText("已使用一张重置卡并刷新额度。", "Reset credit redeemed. Limits refreshed.")
                } else if allowAutoUse, redemption == nil, CodexQuota.eligible(snapshot, preferences: self.preferences, now: .now) {
                    self.redeemCodex(automatically: true)
                }
            case .failure(let error):
                self.codexStatus = (error as? CodexQuota.Error)?.text ?? CodexQuota.Error.unavailable.text
                if redemption == nil { self.codexRefreshError = self.codexStatus }
            }
        }
    }

    func redeemCodex(automatically: Bool) {
        guard let snapshot = codexSnapshot, let credit = snapshot.firstCreditID, !snapshot.fingerprint.isEmpty,
              !isPreview, running, preferences.localCodexRefresh, !networkBusy.contains("codex") else { return }
        if automatically, !CodexQuota.eligible(snapshot, preferences: preferences, now: Date()) { return }
        let file = "redeem-\(snapshot.fingerprint).json"
        let previous = files.load([String: String].self, file) ?? [:]
        if automatically, let timestamp = previous["attempt"].flatMap(TimeInterval.init),
           Date().timeIntervalSince1970 - timestamp < 3600 { return }
        let signature = localID(credit)
        let key = previous["credit"] == signature ? previous["key"] ?? UUID().uuidString : UUID().uuidString
        do {
            try files.write(["credit": signature, "key": key, "attempt": "\(Date().timeIntervalSince1970)"], file)
        } catch {
            codexStatus = uText("无法记录兑换状态，未使用重置卡。", "Could not save the redemption state. No credit was used.")
            return
        }
        refreshCodex(manual: true, redemption: .init(account: snapshot.fingerprint, creditID: credit, key: key), automatically: automatically)
    }
}
