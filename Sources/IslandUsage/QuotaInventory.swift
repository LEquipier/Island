import Foundation

/// Separate local consumption records from snapshot-based provider limits.
/// Never combine windows from different accounts or infer time remaining from tokens.
enum QuotaInventory {
    static func resolve(
        stored: [UsageReading], desktop: [UsageReading],
        preferences: UsagePreferences, agyFailed: Bool, now: Date
    ) -> [UsageReading] {
        guard preferences.enabled else { return [] }
        var byID: [String: UsageReading] = [:]
        let hasConfiguredAgy = preferences.sources.contains { $0.kind == .antigravityCLI }
        let newestClaude = stored.filter { $0.provider == "claude" && $0.account.isEmpty }
            .max { $0.updatedAt < $1.updatedAt }
        for entry in stored where preferences.tracks(entry.provider) {
            guard var current = entry.visibleQuota(at: now) else { continue }
            if hasConfiguredAgy && current.provider == "agy" { continue }
            if let source = preferences.sources.first(where: { $0.id == current.provider }) {
                current.name = source.name
            }
            if current.updatedAt > (byID[current.id]?.updatedAt ?? .distantPast) {
                byID[current.id] = current
            }
        }
        for entry in desktop where preferences.tracks(entry.provider) {
            guard ["agy", "cursor", "claude"].contains(entry.provider),
                let candidate = entry.visibleQuota(at: now), candidate.updatedAt <= now.addingTimeInterval(120)
            else { continue }
            if candidate.provider == "agy" {
                if hasConfiguredAgy { continue }
                if let direct = byID[candidate.id], direct.origin == "agy-cli" {
                    // The CLI includes more model groups. Prefer that snapshot
                    // while current. A failed refresh may use a newer local sample.
                    if candidate.updatedAt <= direct.updatedAt
                        || (!agyFailed && now.timeIntervalSince(direct.updatedAt) < 15 * 60)
                    {
                        continue
                    }
                }
            }
            if candidate.provider == "claude", candidate.account.isEmpty, let known = newestClaude,
                known.origin == "migration" || known.windows.contains(where: { $0.resetsAt != nil }),
                candidate.updatedAt <= known.updatedAt.addingTimeInterval(1)
            {
                // The desktop history carries percentages but no reset times.
                // Never revive an expired window from the same observation.
                if candidate.observedFiveHour == true, abs(known.updatedAt.timeIntervalSince(candidate.updatedAt)) < 1,
                    byID[candidate.id] != nil
                {
                    byID[candidate.id]?.observedFiveHour = true
                }
                continue
            }
            if let prior = byID[candidate.id], prior.updatedAt >= candidate.updatedAt { continue }
            byID[candidate.id] = candidate
        }
        return byID.values.sorted { a, b in a.updatedAt == b.updatedAt ? a.id < b.id : a.updatedAt > b.updatedAt }
    }

    struct Group: Identifiable {
        let id: String
        let accounts: [UsageReading]
        var commonPlan: String? {
            guard let plan = accounts.first?.plan, !plan.isEmpty, accounts.allSatisfy({ $0.plan == plan }) else {
                return nil
            }
            return plan
        }
    }

    // Input is already scoped to the picker and sorted in the panel's stable order.
    // Only the visual container is shared. Account IDs, timers and balances stay separate.
    static func groups(_ readings: [UsageReading]) -> [Group] {
        let accounts = Dictionary(grouping: readings, by: \.provider)
        var seen = Set<String>()
        return readings.compactMap { item in
            guard seen.insert(item.provider).inserted, let rows = accounts[item.provider] else { return nil }
            return Group(id: item.provider, accounts: rows)
        }
    }

    /// Rank providers by their first account, preferring the pinned one.
    static func displayOrder(_ readings: [UsageReading], preferred: String?) -> [UsageReading] {
        var first: [UsageReading] = []
        var extra: [UsageReading] = []
        var providers = Set<String>()
        if let preferred, let selected = readings.first(where: { $0.id == preferred }) {
            providers.insert(selected.provider)
            first.append(selected)
        }
        for reading in readings where reading.id != preferred {
            if providers.insert(reading.provider).inserted { first.append(reading) } else { extra.append(reading) }
        }
        return first + extra
    }
}

extension UsageReading {
    var earliestObservation: Date {
        windows.compactMap(\.observedAt).reduce(updatedAt, min)
    }
    func isHistorical(at now: Date) -> Bool {
        if origin == "migration" || origin == "claude-desktop" { return true }
        guard origin != nil || !windows.isEmpty else { return false }
        return now.timeIntervalSince(earliestObservation) > 3600
    }
    var observedSource: String? {
        switch origin {
        case "orca": return "Orca"
        case "claude-desktop": return "Claude Desktop"
        case "migration": return uText("本机快照", "Local snapshot")
        case "agy-cli": return "Antigravity CLI"
        default: return nil
        }
    }
}

extension UsageBreakdown {
    func activityOnlyProviders(scope: String, readings: [UsageReading], sources: [UsageSource]) -> [String] {
        var linked = Set(readings.map(\.provider))
        for source in sources where source.enabled && linked.contains(source.id) {
            switch source.kind {
            case .deepseek:
                linked.insert("dsh")
                linked.insert("deepseek")
            case .antigravityCLI: linked.insert("agy")
            case .cursorTeam: linked.insert("cursor")
            case .kimiWeb: linked.insert("kimi")
            default: break
            }
        }
        let names = accounts.compactMap { key, value -> String? in
            guard scope.isEmpty || key == scope || value.provider == scope else { return nil }
            return linked.contains(value.provider) ? nil : value.provider
        }
        return Set(names).sorted()
    }
}
