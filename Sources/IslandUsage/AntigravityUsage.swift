import Foundation

/// The CLI does not identify the signed-in account. Treat each successful
/// response as a complete anonymous snapshot, never a patch for another source.
public enum AntigravityUsage {
    static let knownWindows: [String: (label: String, minutes: Int)] = [
        "gemini-5h": ("Gemini 5h", 300),
        "gemini-weekly": ("Gemini 7d", 10_080),
        "3p-5h": ("Claude & GPT 5h", 300),
        "3p-weekly": ("Claude & GPT 7d", 10_080)
    ]
    private static let order = ["Gemini 5h", "Gemini 7d", "Claude & GPT 5h", "Claude & GPT 7d"]

    static func ordered(_ windows: [UsageWindow]) -> [UsageWindow] {
        windows.sorted {
            (order.firstIndex(of: $0.label) ?? order.count) < (order.firstIndex(of: $1.label) ?? order.count)
        }
    }

    public static func decode(_ data: Data, now: Date = Date()) throws -> UsageReading {
        guard data.count <= 1_048_576,
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UsageFailure.invalid }
        return try reading(from: raw, now: now)
    }

    public static func sanitizedJSON(_ data: Data, now: Date = Date()) throws -> Data {
        try JSONEncoder().encode(decode(data, now: now))
    }

    static func reading(from raw: [String: Any], now: Date = Date()) throws -> UsageReading {
        guard (raw["status"] as? String)?.uppercased() == "SUCCESS" else { throw UsageFailure.invalid }
        let (windows, balances) = try AdditionalProviders.antigravity(raw, now: now, anonymous: true)
        guard !windows.isEmpty || !balances.isEmpty else { throw UsageFailure.invalid }
        var snapshot = UsageReading(provider: "agy", name: "Antigravity", plan: "CLI",
                                    windows: windows, balances: balances, updatedAt: now,
                                    validUntil: now.addingTimeInterval(86_400))
        snapshot.origin = "agy-cli"
        return snapshot
    }

    static func needsBaseline(_ reading: UsageReading, previous: UsageReading?) -> Bool {
        guard let previous, previous.id == reading.id, previous.origin == "agy-cli",
              let active = previous.visibleQuota(at: reading.updatedAt) else { return true }
        let known = Set(active.windows.map(\.label))
        return reading.windows.contains { !known.contains($0.label) }
    }
}
