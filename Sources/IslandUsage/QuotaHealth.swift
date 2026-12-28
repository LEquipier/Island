import Foundation
import SwiftUI

/// Short, in-memory series for visible windows only. Never mix accounts,
/// providers, model groups, plans, data sources or reset cycles.
struct QuotaPace {
    struct Sample {
        let date: Date
        let used: Double
    }
    private struct Key: Hashable {
        let id: String
        let origin: String?
        let profile: String?
        let plan: String
        let label: String
        let duration: Int?
        let reset: Date

        init?(_ reading: UsageReading, _ window: UsageWindow) {
            guard let reset = window.resetsAt else { return nil }
            self.reset = reset
            id = reading.id
            origin = reading.origin
            profile = reading.desktopReference
            plan = reading.plan
            label = window.label
            duration = window.durationMinutes
        }
    }
    private var series: [Key: [Sample]] = [:]

    mutating func observe(_ readings: [UsageReading], at now: Date) {
        var live = Set<Key>()
        var duplicates = Set<Key>()
        for reading in readings {
            for window in reading.windows {
                guard let key = Key(reading, window), key.reset > now else { continue }
                guard live.insert(key).inserted else { duplicates.insert(key); continue }
                let date = window.observedAt ?? reading.updatedAt
                guard date <= now.addingTimeInterval(120), date < key.reset else { continue }
                let sample = Sample(date: date, used: window.usedPercent)
                var points = series[key] ?? []
                if let last = points.last {
                    guard date > last.date else { continue }
                    if sample.used < last.used { points.removeAll() }
                }
                points.removeAll { date.timeIntervalSince($0.date) > 3600 }
                // Keep at most one point per minute plus the latest observation.
                if points.count >= 2, date.timeIntervalSince(points[points.count - 2].date) < 60 {
                    points.removeLast()
                }
                points.append(sample)
                series[key] = points
            }
        }
        series = series.filter { live.contains($0.key) && !duplicates.contains($0.key) }
    }

    func rate(for reading: UsageReading, window: UsageWindow) -> Double? {
        guard let key = Key(reading, window), let points = series[key],
              let first = points.first, let last = points.last,
              last.date == (window.observedAt ?? reading.updatedAt), last.used == window.usedPercent else { return nil }
        let seconds = last.date.timeIntervalSince(first.date)
        guard seconds >= 60, last.used > first.used else { return nil }
        return (last.used - first.used) * 3600 / seconds
    }
}

struct QuotaHealth {
    enum Level { case normal, caution, critical }
    let level: Level
    let pointsPerHour: Double?
    let projectedShortfall: Bool

    init(_ window: UsageWindow, sampled: Date, rate: Double?, now: Date) {
        let reserve = 100 - window.usedPercent
        var demand = 0.0
        if let rate, rate > 0, rate.isFinite, let reset = window.resetsAt, reset > now,
           sampled <= now.addingTimeInterval(120), now.timeIntervalSince(sampled) <= 1800 {
            pointsPerHour = rate
            demand = rate * reset.timeIntervalSince(now) / 3600
        } else {
            pointsPerHour = nil
        }
        projectedShortfall = reserve > 0 && demand > reserve
        if reserve <= 5 || projectedShortfall { level = .critical }
        else if reserve <= 25 || demand >= reserve * 0.8 { level = .caution }
        else { level = .normal }
    }

    var color: Color {
        switch level {
        case .normal: return .quotaGreen
        case .caution: return .quotaGold
        case .critical: return .quotaRed
        }
    }

    var explanation: String {
        let state: String
        switch level {
        case .normal: state = uText("额度充足", "Healthy")
        case .caution: state = uText("额度偏紧", "Watch usage")
        case .critical: state = projectedShortfall
            ? uText("按近期速度，可能在重置前用完", "May run out before reset at the recent pace")
            : uText("剩余额度极低或已用完", "Almost or fully depleted")
        }
        guard let pointsPerHour else {
            return state + " · " + uText("仅按剩余比例判断", "Based on remaining percentage only")
        }
        let rate = String(format: "%.1f", pointsPerHour)
        return state + " · " + uText("近期每小时约消耗 \(rate) 个百分点", "Recent usage ≈ \(rate) percentage points per hour")
    }
}

extension UsageCenter {
    func health(_ window: UsageWindow, in reading: UsageReading, now: Date = Date()) -> QuotaHealth {
        QuotaHealth(window, sampled: window.observedAt ?? reading.updatedAt,
                    rate: refreshError(for: reading) == nil ? quotaPace.rate(for: reading, window: window) : nil,
                    now: now)
    }
}
