import Darwin
import Foundation

/// Only the desktop clients' dedicated, local quota histories are read. Retain
/// the latest measurement per anonymous account and window, never source JSON.
struct DesktopQuotaReader {
    private enum Feed {
        case orca, claude
        var folder: String { self == .orca ? "orca" : "Claude" }
        var filename: String { self == .orca ? "orca-usage-readings.json" : "plan-usage-history.json" }
    }

    private enum Provider: String, CaseIterable {
        case agy, cursor, claude
        var name: String {
            switch self {
            case .agy: return "Antigravity"
            case .cursor: return "Cursor"
            case .claude: return "Claude"
            }
        }
    }

    private enum Window: Int, Comparable {
        case geminiShort, geminiWeek, otherShort, otherWeek, cursor, otherModels, claudeShort, claudeWeek

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        var label: String {
            switch self {
            case .geminiShort: return "Gemini 5h"
            case .geminiWeek: return "Gemini 7d"
            case .otherShort: return "Claude & GPT 5h"
            case .otherWeek: return "Claude & GPT 7d"
            case .cursor: return "Cursor Models"
            case .otherModels: return "Other Models"
            case .claudeShort: return "5h"
            case .claudeWeek: return "7d"
            }
        }
    }

    private struct Account: Hashable {
        let provider: Provider
        let fingerprint: String
        init(_ provider: Provider, _ identifier: String) {
            self.provider = provider
            fingerprint = localID(identifier)
        }
    }

    private struct Measurement {
        let observed: Date
        let used: Double
        let minutes: Int
        let reset: Date?

        var expires: Date { reset ?? observed.addingTimeInterval(TimeInterval(minutes * 60)) }

        func window(_ kind: Window) -> UsageWindow {
            var value = UsageWindow(label: kind.label, usedPercent: used, resetsAt: reset, durationMinutes: minutes)
            value.observedAt = observed
            return value
        }
    }

    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
        let changedSeconds: Int
        let changedNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }
    }

    private typealias Object = [String: Any]
    private typealias Snapshot = [Account: [Window: Measurement]]
    private struct Cache {
        var stamp: Stamp?
        var latest: Snapshot = [:]
    }

    private let home: URL
    private var cache: [Feed: Cache] = [:]
    private(set) var parseCount = 0

    init(home: URL) { self.home = home }

    mutating func read(now: Date, disabled: Set<String>) -> [UsageReading] {
        let skipAgy = disabled.contains("agy") || disabled.contains("antigravity")
        if skipAgy && disabled.contains("cursor") { cache[.orca] = nil }
        else { refresh(.orca, now: now) }
        if disabled.contains("claude") { cache[.claude] = nil }
        else { refresh(.claude, now: now) }

        var result: [UsageReading] = []
        // Re-evaluate expiry even when no file changed. One short window expiring
        // must not remove a valid weekly reading, or resurrect an older point.
        for provider in Provider.allCases where !disabled.contains(provider.rawValue) {
            if provider == .agy && skipAgy { continue }
            let feed: Feed = provider == .claude ? .claude : .orca
            guard let snapshot = cache[feed]?.latest else { continue }
            let accounts = snapshot.keys.filter { key in
                key.provider == provider && snapshot[key]?.values.contains { $0.observed <= now && $0.expires > now } == true
            }.sorted { $0.fingerprint < $1.fingerprint }
            for key in accounts {
                guard let measurements = snapshot[key] else { continue }
                let active = measurements.filter { $0.value.observed <= now && $0.value.expires > now }
                guard let latest = active.values.map(\.observed).max() else { continue }
                let windows = active.sorted { $0.key < $1.key }.map { $0.value.window($0.key) }
                let label = accounts.count == 1 ? "" : "ID · " + key.fingerprint.prefix(12)
                var reading = UsageReading(provider: provider.rawValue, name: provider.name, account: label,
                                           windows: windows, updatedAt: latest, validUntil: active.values.map(\.expires).max())
                reading.origin = feed == .orca ? "orca" : "claude-desktop"
                reading.desktopReference = key.fingerprint
                if provider == .claude, measurements[.claudeShort] != nil { reading.observedFiveHour = true }
                result.append(reading)
            }
        }
        return result
    }

    // Walk the fixed components with openat. A linked directory must not turn
    // this reader into an arbitrary file reader, even during file replacement.
    private static let maxBytes = 2 * 1024 * 1024
    private enum FileFailure: Error { case unsafe, transient }

    private static func opened(_ descriptor: Int32) throws -> Int32 {
        guard descriptor < 0 else { return descriptor }
        switch errno {
        case EINTR, EAGAIN, EBUSY, EIO, EMFILE, ENFILE: throw FileFailure.transient
        default: throw FileFailure.unsafe
        }
    }

    private static func checked(_ descriptor: Int32, folder: Bool) throws -> Stamp {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw FileFailure.transient }
        guard info.st_uid == getuid(), info.st_mode & 0o022 == 0,
              info.st_mode & S_IFMT == (folder ? S_IFDIR : S_IFREG),
              folder || (info.st_nlink == 1 && info.st_size >= 0 && info.st_size <= maxBytes)
        else { throw FileFailure.unsafe }
        return Stamp(info)
    }

    private mutating func refresh(_ feed: Feed, now: Date) {
        guard home.isFileURL else { return }
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        do {
            var directory = try Self.opened(open(home.path, flags | O_DIRECTORY))
            defer { close(directory) }
            _ = try Self.checked(directory, folder: true)
            for component in ["Library", "Application Support", feed.folder] {
                let child = try Self.opened(openat(directory, component, flags | O_DIRECTORY))
                close(directory)
                directory = child
                _ = try Self.checked(child, folder: true)
            }
            let fd = try Self.opened(openat(directory, feed.filename, flags))
            defer { close(fd) }
            let stamp = try Self.checked(fd, folder: false)
            guard cache[feed]?.stamp != stamp else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let data = try handle.read(upToCount: Self.maxBytes + 1) ?? Data()
            guard data.count == stamp.size, try Self.checked(fd, folder: false) == stamp else { return }
            // A truncated write can be observed between saves. Remember that
            // stamp, and retry only after another change. No stale data survives
            // deletion or replacement with an unsafe file.
            cache[feed, default: Cache()].stamp = stamp
            parseCount += 1
            guard let object = try? JSONSerialization.jsonObject(with: data) as? Object,
                  let latest = feed == .orca ? Self.orca(object, now: now) : Self.claude(object, now: now) else { return }
            cache[feed]?.latest = latest
        } catch FileFailure.unsafe {
            cache[feed] = nil
        } catch {
            // A transient read failure leaves the last good, still-valid samples intact.
        }
    }

    private static func orcaWindow(_ provider: Substring, _ key: Substring, minutes: Int) -> (Provider, Window)? {
        switch (provider, key, minutes) {
        case ("antigravity", "gemini-5h", 300): return (.agy, .geminiShort)
        case ("antigravity", "gemini-weekly", 10_080): return (.agy, .geminiWeek)
        case ("antigravity", "3p-5h", 300): return (.agy, .otherShort)
        case ("antigravity", "3p-weekly", 10_080): return (.agy, .otherWeek)
        case ("cursor", "Cursor Models", 1...44_640): return (.cursor, .cursor)
        case ("cursor", "Other Models", 1...44_640): return (.cursor, .otherModels)
        default: return nil
        }
    }

    private static func orca(_ object: Object, now: Date) -> Snapshot? {
        guard ProviderDecoder.number(object["version"]) == 1, let series = object["series"] as? Object,
              series.count <= 512 else { return nil }
        var result: Snapshot = [:]
        for (key, raw) in series {
            guard key.utf8.count <= 512 else { continue }
            let parts = key.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0] == "local", !parts[2].isEmpty,
                  let entry = raw as? Object, let duration = ProviderDecoder.number(entry["windowMinutes"]),
                  let minutes = Int(exactly: duration),
                  let (provider, window) = orcaWindow(parts[1], parts[3], minutes: minutes),
                  let points = entry["points"] as? [Any], points.count <= 50_000 else { continue }
            let account = Account(provider, String(parts[2]))
            var latest: Measurement?
            for rawPoint in points {
                guard let point = rawPoint as? [Any], point.count == 3,
                      let seconds = ProviderDecoder.number(point[0]), seconds > 0, seconds <= now.timeIntervalSince1970,
                      let used = ProviderDecoder.number(point[1]), (0...100).contains(used),
                      let reset = ProviderDecoder.number(point[2]), reset > seconds,
                      reset - seconds <= TimeInterval(minutes * 60 + 60) else { continue }
                let observed = Date(timeIntervalSince1970: seconds)
                if let latest, observed < latest.observed { continue }
                latest = Measurement(observed: observed, used: used, minutes: minutes,
                                     reset: Date(timeIntervalSince1970: reset))
            }
            if let latest, latest.expires > now { result[account, default: [:]][window] = latest }
        }
        return result
    }

    private static func claude(_ object: Object, now: Date) -> Snapshot? {
        guard ProviderDecoder.number(object["version"]) == 2,
              let samples = object["samples"] as? [Any], samples.count <= 50_000 else { return nil }
        var result: Snapshot = [:]
        for raw in samples {
            guard let sample = raw as? Object, let millis = ProviderDecoder.number(sample["t"]),
                  millis > 0, millis <= now.timeIntervalSince1970 * 1000,
                  let usage = sample["u"] as? Object else { continue }
            let observed = Date(timeIntervalSince1970: millis / 1000)
            guard now.timeIntervalSince(observed) < 7 * 86400 else { continue }
            guard sample["org"] == nil || sample["org"] is String else { continue }
            let org = sample["org"] as? String ?? ""
            guard org.utf8.count <= 512 else { continue }
            let account = Account(.claude, org)
            guard result.count < 512 || result[account] != nil else { return nil }
            for (key, window, minutes) in [("fh", Window.claudeShort, 300), ("sd", .claudeWeek, 10_080)] {
                guard let used = ProviderDecoder.number(usage[key]), (0...100).contains(used),
                      (result[account]?[window]?.observed ?? .distantPast) <= observed else { continue }
                result[account, default: [:]][window] = Measurement(observed: observed, used: used,
                                                                  minutes: minutes, reset: nil)
            }
        }
        return result
    }
}
