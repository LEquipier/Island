import Foundation
import SQLite3
import Darwin

struct UsageIndexResult {
    var buckets: [UsageBucket]
    var readings: [UsageReading]
    var pending: Int
    var unreadable: Int
    var hasSnapshot = true
}

/// All mutable parser state, file I/O, decompression and SQL work stay off the UI actor.
actor UsageIndex {
    private struct Source {
        let file: URL
        let provider: String
        let account: String
        let key: String
        let session: String
        let size: UInt64
        let inode: UInt64
        let modified: Date
        var compressed: Bool { ["zst", "zstd"].contains(file.pathExtension) }
        var isDB: Bool { file.pathExtension == "db" }
        var isJSON: Bool { file.pathExtension == "json" }
    }

    private let home: URL
    private var quotaReader: DesktopQuotaReader
    private let cache: URL
    private let fm = FileManager.default
    private var index: [String: LogCursor] = [:]
    private var lastSave = Date.distantPast
    private var lastSnapshot = Date.distantPast
    private var lastStat = Date.distantPast
    private var loaded = false
    private var dirty = false
    private var rowsChanged = true
    private var readingsChanged = true
    private var lastUnreadable = 0
    private var lastPending = 0
    private var lastSources: [Source] = []
    private var lastDiscovery = Date.distantPast
    private var lastDirectoryCheck = Date.distantPast
    private var directories: [String: FileStamp] = [:]
    private var recent: [Int] = []
    private var pendingFiles: [Int] = []
    private var retryAfter: [String: Date] = [:]
    private var lastDisabled: Set<String> = []

    init(home: URL, root: URL) {
        self.home = home
        self.quotaReader = DesktopQuotaReader(home: home)
        cache = UsageFiles(root).directory.appendingPathComponent("index-v2.plist")
    }

    // Desktop apps publish quotas independently of token transcript changes.
    // Do not let an unchanged log index suppress a fresh quota sample.
    func desktopQuotas(disabled: Set<String>, now: Date = Date()) -> [UsageReading] {
        quotaReader.read(now: now, disabled: disabled)
    }

    func scan(disabled: Set<String> = [], full: Bool = false, budget: TimeInterval = 0.55,
              now start: Date = Date()) -> UsageIndexResult? {
        if !loaded { autoreleasepool { load() } }
        let deadline = Date().addingTimeInterval(budget)
        let changedFilters = lastDisabled != disabled
        lastDisabled = disabled
        // A new session changes its parent directory. Appending an old session only
        // changes the file, so still check cold file stamps on the 30-second pass.
        let checkDirectories = start.timeIntervalSince(lastDirectoryCheck) >= 30
        let refreshPaths = full || changedFilters || start.timeIntervalSince(lastDiscovery) >= 300 ||
            (checkDirectories && directories.contains { FileStamp($0.key) != $0.value })
        if refreshPaths {
            directories.removeAll(keepingCapacity: true)
            let sources = autoreleasepool { discover(disabled: disabled) }
            guard !Task.isCancelled else { lastDiscovery = .distantPast; return nil }
            let liveKeys = Set(sources.map(\.key))
            if index.keys.contains(where: { !liveKeys.contains($0) }) {
                index = index.filter { liveKeys.contains($0.key) }
                dirty = true
                rowsChanged = true
            }
            retryAfter = retryAfter.filter { liveKeys.contains($0.key) }
            if full { retryAfter.removeAll() }
            lastSources = sources
            lastDiscovery = start
        }
        if refreshPaths || checkDirectories {
            lastDirectoryCheck = start
            lastStat = start
            recent.removeAll(keepingCapacity: true)
            pendingFiles.removeAll(keepingCapacity: true)
            let cutoff = start.addingTimeInterval(-86400)
            for i in lastSources.indices {
                if !refreshPaths { restat(i) }
                let source = lastSources[i]
                if !source.compressed && (source.isDB || source.modified >= cutoff) { recent.append(i) }
                if needsRead(source, at: start) { pendingFiles.append(i) }
            }
            pendingFiles.reverse()
        } else if pendingFiles.isEmpty, budget > 0, start.timeIntervalSince(lastStat) >= 5 {
            lastStat = start
            for i in recent.reversed() {
                restat(i)
                if needsRead(lastSources[i], at: start) { pendingFiles.append(i) }
            }
        }
        // Resume exactly where the previous time slice stopped. Long imports no
        // longer walk every completed and pending cursor for each batch.
        var work = 0
        while let i = pendingFiles.last {
            guard !Task.isCancelled else { return nil }
            if work > 0, Date() >= deadline { break }
            let source = lastSources[i]
            var cursor = index[source.key] ?? LogCursor(provider: source.provider, account: source.account, session: source.session)
            let unchanged = cursor.size == source.size && cursor.modified == source.modified && cursor.inode == source.inode
            work += 1
            if source.isDB || source.compressed || source.isJSON || cursor.inode != source.inode ||
                cursor.offset > source.size || (cursor.size == source.size && !unchanged) || cursor.size > source.size {
                cursor = LogCursor(provider: source.provider, account: source.account, session: source.session)
            }
            cursor.inode = source.inode
            cursor.size = source.size
            cursor.modified = source.modified
            do {
                try autoreleasepool {
                    if source.isDB {
                        try UsageSQL.read(source.file, into: &cursor)
                    } else if source.isJSON {
                        guard source.size < 64 * 1024 * 1024 else { throw UsageFailure.invalid }
                        let bytes = try Data(contentsOf: source.file, options: .mappedIfSafe)
                        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                              let messages = object["messages"] as? [[String: Any]] else { throw UsageFailure.invalid }
                        for msg in messages {
                            cursor.parseGemini(msg, at: Dates.decode(msg["timestamp"]) ?? source.modified)
                        }
                    } else if source.compressed {
                        try readCompressed(source.file, into: &cursor)
                    } else {
                        let handle = try FileHandle(forReadingFrom: source.file)
                        defer { try? handle.close() }
                        try handle.seek(toOffset: cursor.offset)
                        try parseLines(handle, into: &cursor)
                    }
                }
                guard !Task.isCancelled else { return nil }
                cursor.completedInput = true
                let old = index[source.key]
                if !readingsChanged { readingsChanged = cursor.readings != (old?.readings ?? [:]) }
                if !rowsChanged { rowsChanged = cursor.rows != (old?.rows ?? [:]) }
                index[source.key] = cursor
                retryAfter.removeValue(forKey: source.key)
                dirty = true
            } catch {
                // Keep the last good snapshot on transient I/O or database failures.
                guard !Task.isCancelled else { return nil }
                retryAfter[source.key] = start.addingTimeInterval(120)
            }
            pendingFiles.removeLast()
        }
        let pending = pendingFiles.count
        let unreadable = retryAfter.count
        let finishedBatch = lastPending > 0 && pending == 0
        let progressChanged = pending != lastPending || unreadable != lastUnreadable
        lastPending = pending
        lastUnreadable = unreadable
        if dirty && (finishedBatch || (full && pending == 0) || start.timeIntervalSince(lastSave) > 20) {
            autoreleasepool { save() }
        }
        let includeRows = full || changedFilters || rowsChanged || finishedBatch
        guard includeRows || readingsChanged else {
            guard progressChanged || pending > 0 else { return nil }
            return .init(buckets: [], readings: [], pending: pending, unreadable: unreadable, hasSnapshot: false)
        }
        // The first and final snapshots go out immediately. Intermediate archive batches
        // need only update progress instead of copying every row on every pass.
        if !full, pending > 0, !changedFilters, start.timeIntervalSince(lastSnapshot) < 3 {
            return .init(buckets: [], readings: [], pending: pending, unreadable: unreadable, hasSnapshot: false)
        }
        readingsChanged = false
        rowsChanged = false
        lastSnapshot = start
        var current: [String: UsageReading] = [:]
        var rows: [UsageBucket] = []
        if includeRows { rows.reserveCapacity(index.values.reduce(0) { $0 + $1.rows.count }) }
        for source in lastSources {
            guard let cursor = index[source.key] else { continue }
            if includeRows { rows.append(contentsOf: cursor.rows.values) }
            for (key, reading) in cursor.readings {
                if (current[key]?.updatedAt ?? .distantPast) <= reading.updatedAt { current[key] = reading }
            }
        }
        return UsageIndexResult(buckets: rows, readings: Array(current.values), pending: pending, unreadable: unreadable,
                                hasSnapshot: includeRows)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let attrs = try? fm.attributesOfItem(atPath: cache.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? NSNumber)?.intValue ?? Int.max < 64 * 1024 * 1024,
              let bytes = try? Data(contentsOf: cache, options: .mappedIfSafe) else { return }
        index = (try? PropertyListDecoder().decode([String: LogCursor].self, from: bytes)) ?? [:]
    }

    func save() {
        guard dirty else { return }
        do {
            try UsageFiles.makePrivate(cache.deletingLastPathComponent())
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(index)
            guard data.count < 64 * 1024 * 1024 else {
                // Never write a cache larger than the reload ceiling.
                lastSave = Date()
                dirty = false
                return
            }
            try data.write(to: cache, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cache.path)
            lastSave = Date()
            dirty = false
        } catch {
            // The index is a disposable cache, never a requirement for live readings.
        }
    }

    private func discover(disabled: Set<String>) -> [Source] {
        var found: [String: Source] = [:]
        var visited: Set<String> = []

        func track(_ folder: URL) {
            let path = folder.path
            directories[path] = FileStamp(path)
        }

        func add(_ path: URL, _ provider: String, account: String = "") {
            guard !disabled.contains(provider) else { return }
            if path.pathExtension == "db" { track(path.deletingLastPathComponent()) }
            guard let record = stat(path, provider: provider, account: account) else { return }
            if let earlier = found[record.key] {
                if earlier.compressed != record.compressed {
                    if !record.compressed { found[record.key] = record }
                } else if earlier.modified < record.modified { found[record.key] = record }
            } else { found[record.key] = record }
        }

        func visit(_ directory: URL, _ provider: String, _ account: String = "") {
            guard !disabled.contains(provider) else { return }
            track(directory)
            guard fm.fileExists(atPath: directory.path) else { return }
            let resolved = directory.resolvingSymlinksInPath().standardizedFileURL
            track(resolved)
            guard visited.insert(provider + "|" + resolved.path).inserted,
                  let files = fm.enumerator(at: resolved, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey],
                                            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return }
            for case let path as URL in files {
                if Task.isCancelled { break }
                autoreleasepool {
                    if path.hasDirectoryPath { track(path); return }
                    guard ["jsonl", "zst", "zstd", "json"].contains(path.pathExtension),
                          let resource = try? path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                          resource.isRegularFile == true, resource.isSymbolicLink != true else { return }
                    if provider == "gemini" {
                        guard path.deletingLastPathComponent().lastPathComponent == "chats",
                              path.lastPathComponent.hasPrefix("session-") else { return }
                    } else if path.pathExtension == "json" { return }
                    if provider == "codex", !path.lastPathComponent.hasPrefix("rollout-") { return }
                    add(path, provider, account: account)
                }
            }
        }

        let codex = home.appendingPathComponent(".codex")
        visit(codex.appendingPathComponent("sessions"), "codex")
        visit(codex.appendingPathComponent("archived_sessions"), "codex")
        if home == fm.homeDirectoryForCurrentUser, let path = ProcessInfo.processInfo.environment["CODEX_HOME"], path.hasPrefix("/") {
            let selected = URL(fileURLWithPath: path)
            visit(selected.appendingPathComponent("sessions"), "codex", "CLI")
            visit(selected.appendingPathComponent("archived_sessions"), "codex", "CLI")
        }
        let accounts = home.appendingPathComponent("Library/Application Support/orca/codex-accounts")
        track(accounts)
        let children = (try? fm.contentsOfDirectory(at: accounts, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        for account in children {
            let label = "Orca · " + localID(account.lastPathComponent, count: 3)
            visit(account.appendingPathComponent("home/sessions"), "codex", label)
            visit(account.appendingPathComponent("home/archived_sessions"), "codex", label)
        }
        for (name, dir) in [
            ("claude", ".claude/projects"), ("dsh", ".dsh/sessions"), ("dsh", ".dsh-tui/sessions"),
            ("gemini", ".gemini/tmp"), ("pi", ".pi/agent/sessions"), ("ohmypi", ".omp/agent/sessions")
        ] { visit(home.appendingPathComponent(dir), name) }
        if home == fm.homeDirectoryForCurrentUser, let path = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], path.hasPrefix("/") {
            visit(URL(fileURLWithPath: path).appendingPathComponent("projects"), "claude", "CLI")
        }
        add(home.appendingPathComponent(".local/share/opencode/opencode.db"), "opencode")
        add(home.appendingPathComponent(".hermes/state.db"), "hermes")
        let profiles = home.appendingPathComponent(".hermes/profiles")
        track(profiles)
        for profile in (try? fm.contentsOfDirectory(at: profiles, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [] {
            add(profile.appendingPathComponent("state.db"), "hermes", account: "Profile · " + localID(profile.lastPathComponent, count: 3))
        }
        return found.values.sorted { lhs, rhs in
            if lhs.compressed != rhs.compressed { return !lhs.compressed }
            if lhs.isDB != rhs.isDB { return !lhs.isDB }
            return lhs.modified > rhs.modified
        }
    }

    private func needsRead(_ source: Source, at now: Date) -> Bool {
        if let retry = retryAfter[source.key] { return now >= retry }
        guard let cursor = index[source.key] else { return true }
        return !cursor.completedInput || cursor.inode != source.inode || cursor.modified != source.modified || cursor.size != source.size
    }

    private func restat(_ i: Int) {
        let old = lastSources[i]
        if let current = stat(old.file, provider: old.provider, account: old.account, previous: old) {
            lastSources[i] = current
        }
    }

    // Avoid allocating a Foundation attributes dictionary and hashing the same
    // filename for every unchanged transcript. Never follow a linked file.
    private struct FileStamp: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
        let regular: Bool

        init(_ path: String) {
            var info = Darwin.stat()
            let exists = lstat(path, &info) == 0
            inode = exists ? UInt64(info.st_ino) : 0
            size = exists ? UInt64(max(0, info.st_size)) : 0
            modified = exists ? Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) +
                Double(info.st_mtimespec.tv_nsec) / 1_000_000_000) : .distantPast
            regular = exists && (info.st_mode & S_IFMT) == S_IFREG
        }
    }

    private func stat(_ file: URL, provider: String, account: String, previous: Source? = nil) -> Source? {
        let path = file.path
        let stamp = FileStamp(path)
        guard stamp.regular else { return nil }
        let inode = stamp.inode
        var modified = stamp.modified
        var size = stamp.size
        if file.pathExtension == "db" {
            let wal = FileStamp(path + "-wal")
            if wal.regular {
                size += wal.size
                modified = max(modified, wal.modified)
            }
        }
        if let previous {
            return .init(file: file, provider: provider, account: account, key: previous.key, session: previous.session,
                         size: size, inode: inode, modified: modified)
        }
        var stem = file.deletingPathExtension().lastPathComponent
        if stem.hasSuffix(".jsonl") { stem.removeLast(6) }
        if provider == "codex", stem.count >= 36, UUID(uuidString: String(stem.suffix(36))) != nil { stem = String(stem.suffix(36)) }
        let key = localID(provider + ":" + (provider == "codex" ? stem : file.path))
        return .init(file: file, provider: provider, account: account, key: key, session: localID(stem),
                     size: size, inode: inode, modified: modified)
    }

    private func parseLines(_ handle: FileHandle, into cursor: inout LogCursor) throws {
        let limit = 4_194_304
        let capacity = 256 * 1024
        let fd = handle.fileDescriptor
        let chunk = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { chunk.deallocate() }
        var fragment = Data()
        var skipped = false
        var offset = cursor.offset
        var total: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(fd, chunk, capacity)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw UsageFailure.invalid
            }
            total += UInt64(count)
            guard total < 4_294_967_296 else { throw UsageFailure.invalid }
            // Use one reusable chunk and search for line boundaries with libc. This avoids
            // allocating a Data/NSData pair for every line and every suffix of a transcript.
            autoreleasepool {
                var position = 0
                while position < count {
                    let start = chunk.advanced(by: position)
                    let end = memchr(start, 10, count - position)
                    let length = end.map { start.distance(to: $0) } ?? count - position
                    if !skipped && fragment.isEmpty && (end != nil || length >= 640) {
                        let raw = UnsafeRawBufferPointer(start: start, count: min(length, 640))
                        skipped = !cursor.matches(raw)
                    }
                    if !skipped {
                        if fragment.count + length >= limit {
                            skipped = true
                            fragment = Data()
                        } else if end != nil && fragment.isEmpty && length > 0 {
                            // The decoder consumes this non-owning view synchronously before
                            // the next read. Only validated scalar fields enter the cursor.
                            let line = Data(bytesNoCopy: start, count: length, deallocator: .none)
                            cursor.parse(line: line, fallbackDate: cursor.modified, matched: true)
                        } else if length > 0 {
                            fragment.append(start.assumingMemoryBound(to: UInt8.self), count: length)
                            if fragment.count >= 640 && !fragment.withUnsafeBytes({ cursor.matches($0) }) {
                                skipped = true
                                fragment = Data()
                            }
                        }
                    }
                    guard end != nil else { break }
                    if !skipped && !fragment.isEmpty { cursor.parse(line: fragment, fallbackDate: cursor.modified) }
                    if !fragment.isEmpty { fragment = Data() }
                    position += length + 1
                    cursor.offset = offset + UInt64(position)
                    skipped = false
                }
            }
            offset += UInt64(count)
        }
        // A currently-written partial line is retried when the file grows.
        if !skipped && !fragment.isEmpty, (try? JSONSerialization.jsonObject(with: fragment)) != nil {
            cursor.parse(line: fragment, fallbackDate: cursor.modified)
            cursor.offset = offset
        }
    }

    private func readCompressed(_ file: URL, into cursor: inout LogCursor) throws {
        let executables = ["/usr/bin/zstd", "/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"]
        guard let tool = executables.first(where: fm.isExecutableFile(atPath:)) else { throw UsageFailure.unknown }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["--quiet", "--decompress", "--stdout", "--memory=256MB", "--", file.path]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        do {
            try parseLines(output.fileHandleForReading, into: &cursor)
        } catch {
            try? output.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UsageFailure.invalid }
    }
}

private enum UsageSQL {
    static func read(_ source: URL, into cursor: inout LogCursor) throws {
        var db: OpaquePointer?
        // macOS /var and user-selected profile directories may themselves be symlinks.
        // Canonicalize the parent while still rejecting a linked database file.
        guard let canonical = realpath(source.deletingLastPathComponent().path, nil) else { throw UsageFailure.invalid }
        defer { free(canonical) }
        let path = String(cString: canonical) + "/" + source.lastPathComponent
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            throw UsageFailure.invalid
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)
        sqlite3_exec(db, "PRAGMA query_only = TRUE; PRAGMA trusted_schema = OFF;", nil, nil, nil)
        let isHermes = cursor.provider == "hermes"
        let sql = isHermes ? """
            SELECT id, started_at, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
                   reasoning_tokens, coalesce(actual_cost_usd, estimated_cost_usd), message_count FROM sessions
            """ : """
            SELECT session_id, time_created, json_extract(data,'$.modelID'), json_extract(data,'$.tokens.input'),
                   json_extract(data,'$.tokens.output'), json_extract(data,'$.tokens.cache.read'), json_extract(data,'$.tokens.cache.write'),
                   json_extract(data,'$.tokens.reasoning'), json_extract(data,'$.cost'), json_extract(data,'$.role') = 'user'
            FROM message WHERE json_valid(data)
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw UsageFailure.invalid }
        defer { sqlite3_finalize(statement) }
        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        func count(_ column: Int32) -> Int { max(0, min(1_000_000_000_000, Int(sqlite3_column_int64(statement, column)))) }
        var previousID: String?
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            try Task.checkCancellation()
            let id = text(0)
            if id != previousID { cursor.session = localID(id); previousID = id }
            let timestamp = sqlite3_column_double(statement, 1)
            let date = Dates.decode(NSNumber(value: timestamp)) ?? cursor.modified
            cursor.model = cursor.cleanLabel(text(2)) ?? ""
            let cost = sqlite3_column_double(statement, 8)
            let tokens = UsageTokens(input: count(3), output: count(4), cacheRead: count(5), cacheWrite: count(6), reasoning: count(7))
            cursor.record(at: date, tokens: tokens, messages: count(9), actualCost: cost > 0 && cost.isFinite ? cost : nil)
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else { throw UsageFailure.invalid }
    }
}
