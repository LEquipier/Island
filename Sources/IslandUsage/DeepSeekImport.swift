import Darwin
import Foundation

/// A single, explicitly selected DSH directory. No home-directory search,
/// environment lookup, shell expansion, bookmarks or ongoing file access.
enum DeepSeekImport {
    enum Failure: Error {
        case missing, unsafe, duplicate, exposed

        var message: String {
            switch self {
            case .missing:
                return uText("找不到可用的 DEEPSEEK_API_KEY。请确认目录和文件格式，或手动输入。",
                             "No usable DEEPSEEK_API_KEY found. Check the folder and file format or enter the key manually.")
            case .unsafe:
                return uText("无法安全读取该目录。请检查文件权限，或手动输入密钥。",
                             "Cannot read this folder safely. Check file permissions or enter the key manually.")
            case .duplicate:
                return uText("已添加此 DeepSeek 密钥。请编辑已有来源。",
                             "This DeepSeek key is already connected. Edit its existing source.")
            case .exposed:
                return uText("请勿在名称或备注中填写密钥。", "Keep the API key out of names and labels.")
            }
        }
    }

    private static let field = "DEEPSEEK_API_KEY"
    private static let maximumBytes = 256 * 1024

    static func key(in directory: URL) throws -> String {
        guard directory.isFileURL else { throw Failure.unsafe }
        let folder = open(directory.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw Failure.unsafe }
        defer { close(folder) }
        if let yaml = try contents(".credentials.yaml", in: folder), let stored = try yamlKey(yaml) {
            return stored
        }
        if let env = try contents(".env", in: folder), let fallback = try envKey(env) {
            return fallback
        }
        throw Failure.missing
    }

    private static func contents(_ name: String, in folder: Int32) throws -> String? {
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unsafe
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var stat = Darwin.stat()
        let forbidden: mode_t = name == ".credentials.yaml" ? 0o077 : 0o022
        guard fstat(fd, &stat) == 0, stat.st_mode & S_IFMT == S_IFREG,
              stat.st_uid == getuid(), stat.st_mode & forbidden == 0,
              stat.st_size >= 0, stat.st_size <= maximumBytes else { throw Failure.unsafe }
        let bytes: Data
        do { bytes = try handle.read(upToCount: maximumBytes + 1) ?? Data() }
        catch { throw Failure.unsafe }
        guard bytes.count == stat.st_size, !bytes.contains(0),
              let text = String(data: bytes, encoding: .utf8) else { throw Failure.unsafe }
        return text.hasPrefix("\u{feff}") ? String(text.dropFirst()) : text
    }

    // DSH's version 1 store exposes a single scalar under refs. Do not
    // interpret other providers' records, YAML tags, aliases or nested values.
    private static func yamlKey(_ text: String) throws -> String? {
        var versionSeen = false
        var refsSeen = false
        var inRefs = false
        var indentation: Int?
        var key: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let body = String(line.prefix { $0 != "#" }).trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { continue }
            let spaces = line.prefix { $0 == " " }.count
            if spaces == 0 {
                inRefs = false
                guard let colon = body.firstIndex(of: ":") else { continue }
                let name = body[..<colon].trimmingCharacters(in: .whitespaces)
                let value = body[body.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if name == "version" {
                    guard !versionSeen, value == "1" else { throw Failure.missing }
                    versionSeen = true
                } else if name == "refs" {
                    guard !refsSeen, value.isEmpty || value == "{}" else { throw Failure.missing }
                    refsSeen = true
                    inRefs = value.isEmpty
                }
            } else if inRefs {
                if indentation == nil { indentation = spaces }
                guard spaces == indentation, let colon = body.firstIndex(of: ":") else { continue }
                let name = body[..<colon].trimmingCharacters(in: .whitespaces)
                guard name == field else { continue }
                guard key == nil else { throw Failure.missing }
                key = try literal(String(body[body.index(after: colon)...]))
            }
        }
        guard versionSeen else { throw Failure.missing }
        return key
    }

    private static func envKey(_ text: String) throws -> String? {
        var key: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let body = line.trimmingCharacters(in: .whitespaces)
            guard !body.hasPrefix("#"), let equals = body.firstIndex(of: "=") else { continue }
            let fields = body[..<equals].split(whereSeparator: \.isWhitespace)
            let value = body[body.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            // A line inside another variable's quoted multiline value must
            // never be treated as a separate API-key assignment.
            if let quote = value.first, quote == "'" || quote == "\"" || quote == "\u{60}" {
                guard value.dropFirst().contains(quote) else { throw Failure.missing }
            }
            guard fields == [Substring(field)] || fields == ["export", Substring(field)] else { continue }
            guard key == nil else { throw Failure.missing }
            key = try literal(String(value.prefix { $0 != "#" }))
        }
        return key
    }

    private static func literal(_ raw: String) throws -> String {
        var value = raw.trimmingCharacters(in: .whitespaces)
        if let quote = value.first, quote == "'" || quote == "\"", value.last == quote, value.count > 1 {
            value = String(value.dropFirst().dropLast())
        }
        guard value.range(of: #"^sk-[A-Za-z0-9_-]{1,4096}\z"#, options: .regularExpression) != nil else {
            throw Failure.missing
        }
        return value
    }

    /// Compare only the application's saved DeepSeek items at explicit save
    /// time. No credential hashes, key fragments or paths enter preferences.
    static func needsWrite(_ token: String, for source: UsageSource, label: String?,
                           sources: [UsageSource], read: (String) throws -> Data?) throws -> Bool {
        guard !token.isEmpty, !source.name.contains(token), label?.contains(token) != true else { throw Failure.exposed }
        let bytes = Data(token.utf8)
        var unchanged = false
        for existing in sources where existing.kind == .deepseek {
            guard try read(existing.id) == bytes else { continue }
            guard existing.id == source.id else { throw Failure.duplicate }
            unchanged = true
        }
        return !unchanged
    }
}
