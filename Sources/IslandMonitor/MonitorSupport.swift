import Foundation
import Darwin
import IslandCore

typealias Object = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func string(_ keys: String...) -> String {
        for key in keys {
            if let value = self[key] as? String, !value.isEmpty { return value }
        }
        return ""
    }

    func object(_ key: String) -> Object { self[key] as? Object ?? [:] }
    func objects(_ key: String) -> [Object] { self[key] as? [Object] ?? [] }
    func number(_ keys: String...) -> Double? {
        for key in keys {
            if let value = self[key] as? NSNumber, value.doubleValue.isFinite { return value.doubleValue }
            if let value = self[key] as? String, let number = Double(value), number.isFinite { return number }
        }
        return nil
    }
}

extension Dictionary where Key == String, Value == String {
    func firstValue(_ keys: String...) -> String {
        for key in keys {
            if let value = self[key], !value.isEmpty { return value }
        }
        return ""
    }
    mutating func put(_ key: String, _ value: String) {
        if !value.isEmpty { self[key] = value }
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    func clipped(_ length: Int) -> String {
        // Work on scalars for a strict memory bound even on a malformed combining sequence.
        let prefix = unicodeScalars.prefix(length)
        return prefix.endIndex == endIndex ? self : String(prefix) + "…"
    }

    func matches(_ pattern: String) -> Bool {
        range(of: pattern, options: .regularExpression) != nil
    }
}

enum MonitorJSON {
    static func object(_ data: Data) -> Object? {
        guard !data.isEmpty, data.count <= 16 * 1_024 * 1_024 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? Object
    }

    static func object(_ string: String) -> Object {
        if string.isEmpty { return [:] }
        return object(Data(string.utf8)) ?? [:]
    }

    static func text(_ value: Any?, maximum: Int = 4096) -> String {
        if let string = value as? String { return string.clipped(maximum).trimmed }
        if let blocks = value as? [Object] {
            var parts: [String] = []
            for block in blocks.prefix(32) {
                let kind = block.string("type", "kind")
                guard ["", "text", "input_text", "output_text", "text_delta", "markdown", "message"].contains(kind) else { continue }
                let part = block.string("text", "content", "value")
                if !part.isEmpty { parts.append(part.clipped(maximum)) }
            }
            return parts.joined(separator: "\n").clipped(maximum).trimmed
        }
        if let value = value as? Object {
            return value.string("text", "content", "message").clipped(maximum).trimmed
        }
        return ""
    }

    static func encode(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

enum MonitorText {
    // Do not expose a shell's environment, private arguments or tool responses in a card.
    private static let sensitive: [NSRegularExpression] = [
        #"(?i)(?:Bearer|Basic)\s+[^\s,'";]+"#,
        #"(?i)(?:(?:[A-Z0-9_-]*?(?:api[_-]?key|password|passwd|token|secret|access[_-]?key|cookie|authorization))['"]?\s*(?:[=:]|\s)\s*)(?:'[^'\n]*'|"[^"\n]*"|[^\s,;]+)"#,
        #"\b(?:sk-(?:proj-|ant-)?[a-zA-Z0-9_-]{16,}|gh[pousr]_[a-zA-Z0-9_]{18,}|github_pat_[A-Za-z0-9_]{15,}|xox[baprs]-[A-Za-z0-9-]{12,})\b"#,
        #"(?i)[a-z][a-z0-9+.-]*://[^\s/:@]+:[^\s/@]+@"#,
        #"(?s)-----BEGIN [^\n]*PRIVATE KEY-----.*?(?:-----END [^\n]*PRIVATE KEY-----|\z)"#
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    static func clean(_ text: String, max length: Int = 4096) -> String {
        if text.isEmpty { return "" }
        var text = text.clipped(length + 256).trimmed
        for expression in sensitive {
            text = expression.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "••••")
        }
        return text.clipped(length)
    }

    static func prompt(_ text: String) -> String {
        let text = text.trimmed
        let ignored = [
            "<environment_context>", "<system-reminder>", "<local-command-caveat>",
            "<local-command-stdout>", "<turn_aborted>", "<permissions instructions>",
            "<user_instructions>", "<environment-context>", "<command-name>",
            "<INSTRUCTIONS>", "# AGENTS.md instructions", "# Context from my IDE:",
            "<subagent_notification>", "<task-notification>", "<developer_instructions>"
        ]
        // IDE wrappers sometimes contain a useful user message after the boilerplate.
        for marker in ["## My request for Codex:", "## My request for Claude:", "<user_query>"] {
            if let range = text.range(of: marker) {
                return clean(String(text[range.upperBound...]).replacingOccurrences(of: "</user_query>", with: ""), max: 2048)
            }
        }
        if ignored.contains(where: text.hasPrefix) { return "" }
        return clean(text, max: 2048)
    }
}

enum MonitorTime {
    static func parse(_ value: Any?) -> Date? {
        if let number = value as? NSNumber { return date(number.doubleValue) }
        guard let string = value as? String, !string.isEmpty else { return nil }
        if let number = Double(string) { return date(number) }
        if let time = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) { return time }
        if let time = try? Date.ISO8601FormatStyle().parse(string) { return time }
        return try? Date.ISO8601FormatStyle(dateTimeSeparator:.space, includingFractionalSeconds:true).parse(string)
    }

    static func date(_ number: Double) -> Date? {
        guard number.isFinite, number > 0, number < 1e17 else { return nil }
        let seconds = number > 1e14 ? number / 1_000_000 : (number > 1e11 ? number / 1_000 : number)
        return Date(timeIntervalSince1970: seconds)
    }

    static func integer(_ value: Double) -> String {
        String(Int(min(9_000_000_000_000_000, max(value, 0)).rounded()))
    }
}

/// A small stat value also guards against replacing a regular file with a FIFO or a link.
struct FileStamp: Equatable {
    let inode: UInt64
    let size: Int64
    let modified: Date
    let owner: uid_t
    let mode: mode_t

    init?(_ file: URL) {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.init(info)
    }

    init(_ info: stat) {
        inode = info.st_ino
        size = info.st_size
        modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        owner = info.st_uid
        mode = info.st_mode
    }
}

enum LocalFile {
    static func openRead(_ url: URL, stamp: FileStamp) -> FileHandle? {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_ino == stamp.inode,
              info.st_uid == getuid() else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func read(_ url: URL, limit: Int, stamp known: FileStamp? = nil) -> Data? {
        guard let stamp = known ?? FileStamp(url), stamp.size > 0, stamp.size <= limit,
              let file = openRead(url, stamp: stamp) else { return nil }
        defer { try? file.close() }
        return try? file.read(upToCount: limit)
    }

    static func children(_ root: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])) ?? []
    }

    static func directories(_ root: URL) -> [URL] {
        children(root).filter(ownedDirectory)
    }

    static func ownedDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
    }

    static func exists(_ root: URL) -> Bool {
        var flag: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.path, isDirectory: &flag) && flag.boolValue
    }
}

/// Child processes only run fixed system or application commands. No login shell or command interpolation.
struct MonitorCommand {
    let status: Int32
    let output: Data

    static func executable(_ paths: [String]) -> URL? {
        guard let path = paths.first(where: { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval = 2, limit: Int = 128 * 1024, environment: [String: String] = [:]) -> Self? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        let baseEnv = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path, "USER": NSUserName(),
                       "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
                       "LANG": "en_US.UTF-8", "TMPDIR": NSTemporaryDirectory()]
        process.environment = baseEnv.merging(environment) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let read = pipe.fileHandleForReading
        do { try process.run() } catch { return nil }
        defer {
            if process.isRunning { process.terminate() }
            try? read.close()
        }
        let until = DispatchTime.now() + timeout
        let fd = read.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 16384)
        var data = Data()
        while DispatchTime.now() < until {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 40)
            if ready < 0 && errno == EINTR { continue }
            if ready < 0 { return nil }
            if ready > 0 {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
                if count > 0 {
                    guard data.count + count <= limit else { return nil }
                    data.append(contentsOf: buffer.prefix(count))
                    continue
                }
                if count < 0 && errno != EAGAIN && errno != EINTR { return nil }
            }
            if !process.isRunning {
                return Self(status: process.terminationStatus, output: data)
            }
            if ready > 0 { usleep(2_000) }
        }
        return nil
    }
}
