import Foundation

struct RemoteUsage {
    typealias Object = [String: Any]

    static func validate(_ source: UsageSource) throws {
        guard !source.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              source.name.count <= 64, (0...1440).contains(source.refreshMinutes ?? 5) else { throw UsageFailure.invalid }
        switch source.kind {
        case .script, .deepseek: break
        case .miniMax,.miniMaxCN,.glm,.zai,.cursorTeam,.xai,.antigravityCLI,.kimiWeb:
            try AdditionalProviders.validate(source)
        case .relay:
            _ = try UsageTransport.base(source.server, acceptsLoopback: true)
            guard source.userID.range(of: #"^[0-9]{1,30}\z"#, options: .regularExpression) != nil else { throw UsageFailure.invalid }
        case .devin:
            guard source.userID.range(of: #"^org-[A-Za-z0-9_-]{1,120}\z"#, options: .regularExpression) != nil else { throw UsageFailure.invalid }
        }
    }

    static func read(_ source: UsageSource, token: String,
                     home: URL = FileManager.default.homeDirectoryForCurrentUser) async throws -> UsageReading {
        try validate(source)
        if source.kind.isAdditional {
            return try await AdditionalProviders.read(source,token:token,home:home)
        }
        guard !token.isEmpty, token.rangeOfCharacter(from: .whitespacesAndNewlines) == nil, token.count <= 8192 else { throw UsageFailure.auth }
        func get(_ url: URL) async throws -> Object {
            var request = URLRequest(url: url)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if source.kind == .relay { request.setValue(source.userID, forHTTPHeaderField: "New-Api-User") }
            return try await UsageTransport.shared.json(request)
        }
        switch source.kind {
        case .script,.miniMax,.miniMaxCN,.glm,.zai,.cursorTeam,.xai,.antigravityCLI,.kimiWeb: throw UsageFailure.invalid
        case .relay:
            let url = try UsageTransport.base(source.server, acceptsLoopback: true).url.appendingPathComponent("api/user/self")
            return try relay(try await get(url), source: source)
        case .deepseek:
            let data = try await get(URL(string: "https://api.deepseek.com/user/balance")!)
            return try deepseek(data, source: source)
        case .devin:
            let prefix = "https://api.devin.ai/v3/"
            let cycles = try await get(URL(string: prefix + "enterprise/consumption/cycles")!)
            let now = Int(Date().timeIntervalSince1970)
            guard let current = (cycles["items"] as? [Object])?.first(where: {
                ($0["after"] as? Int ?? Int.max) <= now && ($0["before"] as? Int ?? 0) > now
            }), let start = current["after"] as? Int, let end = current["before"] as? Int else { throw UsageFailure.invalid }
            let limits = try await get(URL(string: prefix + "enterprise/usage-policies/budgets")!)
            let daily = try await get(URL(string: prefix + "organizations/\(source.userID)/consumption/daily?time_after=\(start)&time_before=\(end)")!)
            return try devin(daily: daily, limits: limits, end: end, source: source)
        }
    }

    static func relay(_ data: Object, source: UsageSource) throws -> UsageReading {
        guard data["success"] as? Bool != false else { throw UsageFailure.auth }
        guard let item = data["data"] as? Object, let quota = ProviderDecoder.decimal(item["quota"]) else { throw UsageFailure.invalid }
        let balance = quota / 500_000
        let total = ProviderDecoder.decimal(item["used_quota"]).map { ($0 + quota) / 500_000 }
        let amount = UsageAmount(value: balance, limit: total, unit: "USD", isCurrency: true)
        return .init(provider: source.id, name: source.name, balances: [amount])
    }

    static func deepseek(_ data: Object, source: UsageSource) throws -> UsageReading {
        guard let items = data["balance_infos"] as? [Object] else { throw UsageFailure.invalid }
        let balances = items.compactMap { info -> UsageAmount? in
            guard let unit = info["currency"] as? String, ["USD", "CNY"].contains(unit),
                  let value = ProviderDecoder.decimal(info["total_balance"]) else { return nil }
            return UsageAmount(value: value, unit: unit, isCurrency: true)
        }
        guard !balances.isEmpty else { throw UsageFailure.invalid }
        return .init(provider: source.id, name: source.name, balances: balances)
    }

    static func devin(daily: Object, limits: Object, end: Int, source: UsageSource) throws -> UsageReading {
        let entries = limits["items"] as? [Object] ?? []
        guard let budget = entries.first(where: {
            ($0["org_ids"] as? [String]) == [source.userID] && $0["status"] as? String == "active"
        }), let total = ProviderDecoder.decimal(budget["temporary_cycle_acu_limit"]) ?? ProviderDecoder.decimal(budget["cycle_acu_limit"]),
              total > 0, let used = ProviderDecoder.decimal(daily["total_acus"]) else { throw UsageFailure.invalid }
        let window = UsageWindow(label: "ACU", usedPercent: NSDecimalNumber(decimal: used / total * 100).doubleValue,
                                 resetsAt: Date(timeIntervalSince1970: Double(end)), durationMinutes: 43_200,
                                 amount: .init(value: used, limit: total, unit: "ACU"))
        return .init(provider: source.id, name: source.name, plan: "Enterprise", windows: [window])
    }
}

extension UsageCenter {
    /// Called by the manual refresh action only. Never add this fallback to
    /// refreshNetwork, which also runs at startup and on the background timer.
    public func refreshLocalAntigravityIfAvailable() {
        guard home.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path else { return }
        requestLocalAntigravity()
    }

    private var canRequestLocalAntigravity: Bool {
        running && !isPreview && preferences.tracks("agy") && !preferences.disabledProviders.contains("antigravity") &&
        !preferences.sources.contains { $0.kind == .antigravityCLI }
    }

    func requestLocalAntigravity() {
        let id = "agy"
        guard canRequestLocalAntigravity, sourceTasks[id] == nil,
              AntigravityQuotaCLI.localExecutable(in: home) != nil else { return }
        let cli = AntigravityQuotaCLI(home: home, localOnly: true)
        networkBusy.insert(id)
        sourceTasks[id] = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.networkBusy.remove(id)
                    self?.sourceTasks.removeValue(forKey: id)
                }
            }
            guard self?.canRequestLocalAntigravity == true, !Task.isCancelled else { return }
            do {
                let raw = try await cli.run()
                guard let self, !Task.isCancelled, self.canRequestLocalAntigravity else { return }
                let reading = try AntigravityUsage.reading(from: raw)
                let baseline = self.lastError[id] != nil ||
                    AntigravityUsage.needsBaseline(reading, previous: self.latest(id))
                self.accept(.init(source: id, reading: reading), baseline: baseline)
            } catch {
                guard let self, !Task.isCancelled, self.canRequestLocalAntigravity else { return }
                self.accept(.init(source: id, failure: error as? UsageFailure ?? .unknown))
            }
        }
    }

    func refreshNetwork(force: Bool) {
        guard preferences.enabled, running, !isPreview else { return }
        refreshCodex(manual: force, allowAutoUse: !force)
        let now = Date()
        for source in preferences.sources where source.enabled && source.kind != .script {
            guard force || (source.refreshMinutes != 0 && now >= (sourceRefresh[source.id] ?? .distantPast)) else { continue }
            refreshSource(source)
        }
    }

    func refreshSource(_ source: UsageSource) {
        guard running, !isPreview, preferences.tracks(source.id), source.kind != .script, sourceTasks[source.id] == nil else { return }
        let id = source.id
        networkBusy.insert(id)
        sourceTasks[id] = Task { [weak self, vault, home] in
            defer {
                // A cancelled, superseded task no longer owns this source ID.
                if !Task.isCancelled {
                    self?.networkBusy.remove(id)
                    self?.sourceTasks.removeValue(forKey:id)
                }
            }
            var envelope = UsageEnvelope(source: id)
            do {
                let token = source.kind.requiresSecret ? String(decoding:try vault.get(id),as:UTF8.self) : ""
                try Task.checkCancellation()
                envelope.reading = try await RemoteUsage.read(source, token: token, home: home)
            } catch { envelope.failure = error as? UsageFailure ?? .network }
            guard !Task.isCancelled, let self, self.running,
                  self.preferences.sources.contains(where: { $0 == source }) else { return }
            let delay = max(source.refreshMinutes ?? 5, envelope.failure == .rateLimited ? 15 : 1)
            self.sourceRefresh[id] = Date().addingTimeInterval(Double(delay) * 60)
            let baseline: Bool
            if source.kind == .antigravityCLI, let reading = envelope.reading {
                baseline = self.lastError[id] != nil || AntigravityUsage.needsBaseline(reading, previous: self.latest(id))
            } else { baseline = false }
            self.accept(envelope, baseline: baseline)
        }
    }

    func saveSource(_ source: UsageSource, token: String, accountLabel: String? = nil) throws {
        guard !isPreview else { return }
        try RemoteUsage.validate(source)
        let old = preferences.sources.first(where: { $0.id == source.id })
        if let old, old.kind != source.kind { throw UsageFailure.invalid }
        let label = accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (label?.count ?? 0) <= 64 else { throw UsageFailure.invalid }
        if source.kind.requiresSecret {
            let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty {
                guard let old, source.server == old.server, source.userID == old.userID, source.kind == old.kind else { throw UsageFailure.auth }
            } else {
                guard clean.count <= 8192, clean.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { throw UsageFailure.auth }
                if source.kind.isAdditional { try AdditionalProviders.validateToken(clean,kind:source.kind) }
                let write = source.kind == .deepseek
                    ? try DeepSeekImport.needsWrite(clean, for: source, label: label, sources: preferences.sources, read: vault.existing)
                    : true
                if write {
                    try vault.save(Data(clean.utf8), for: source.id)
                    if old != nil { forgetSourceSnapshot(source.id) }
                }
            }
        }
        if old != nil {
            sourceTasks.removeValue(forKey:source.id)?.cancel()
            networkBusy.remove(source.id)
            sourceRefresh.removeValue(forKey:source.id)
        }
        var updated = preferences
        if let index = updated.sources.firstIndex(where: { $0.id == source.id }) { updated.sources[index] = source }
        else { updated.sources.append(source) }
        if source.kind == .deepseek, let label {
            updated.accountNames[UsageReading.id(source.id, "")] = label.isEmpty ? nil : label
        }
        preferences = updated
        if source.enabled && source.kind != .script { refreshSource(source) }
    }

    func deleteSource(_ source: UsageSource) throws {
        guard !isPreview else { return }
        if source.kind.requiresSecret { try vault.remove(source.id) }
        var value = preferences
        value.sources.removeAll { $0.id == source.id }
        func matches(_ id: String) -> Bool { id == source.id || id.hasPrefix(source.id + ":") }
        value.accountNames = value.accountNames.filter { !matches($0.key) }
        value.bindings = value.bindings.filter { !matches($0.value) }
        if matches(value.preferredProvider) { value.preferredProvider = "auto" }
        value.menuBarProviders.removeAll(where: matches)
        sourceRefresh.removeValue(forKey: source.id)
        preferences = value
    }
}
