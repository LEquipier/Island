import Darwin
import Foundation
import IslandCore

/// A separate profile keeps previews, migration tests and command-line smoke runs
/// from writing hooks under the login user's home directory.
struct IntegrationPaths: Sendable {
    let home: URL
    let root: URL
    var helper: URL { root.appendingPathComponent("bin/island") }
    var manifests: URL { root.appendingPathComponent("integrations", isDirectory: true) }
    var registry: URL { root.appendingPathComponent("hooks/state.json") }
    var run: URL { root.appendingPathComponent("run", isDirectory: true) }
    var socket: URL {
        let path = run.appendingPathComponent("island.sock")
        if path.path.utf8.count < 104 { return path }
        // Darwin limits sun_path to 104 bytes, including the terminator. Scope
        // the short path by uid/profile and require a private, owned directory.
        let name = root.standardizedFileURL.path.utf8.reduce(UInt64(14695981039346656037)) {
            ($0 ^ UInt64($1)) &* 1099511628211
        }
        return URL(fileURLWithPath: "/tmp/island-\(geteuid())-\(String(name, radix: 16))/island.sock")
    }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, root: URL? = nil) {
        let realHome = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let explicitHome = realHome.path != home.standardizedFileURL.path
        self.root = (root ?? (explicitHome ? home.appendingPathComponent(".island") : IslandPaths.root)).standardizedFileURL
        let isolated = self.root.path != realHome.appendingPathComponent(".island").path
        self.home = !explicitHome && isolated ? self.root.appendingPathComponent("config-home") : home.standardizedFileURL
    }
}

public enum IntegrationError: Error, LocalizedError, Sendable {
    case invalid(String)
    case unsafePath(String)
    case changed(String)
    case io(String, Int32)
    case conflict(String)
    case unavailable
    case busy
    case tooLarge
    case timedOut

    public var errorDescription: String? {
        let t = IslandText.t
        switch self {
        case .invalid(let value): return t("无效的配置或事件", "Invalid configuration or event") + " · " + value
        case .unsafePath(let path): return t("无法安全读写路径", "Cannot safely access") + " · " + path
        case .changed(let path): return t("文件已被其他工具修改，请刷新后重试", "File changed. Refresh and try again") + " · " + path
        case .io(let path, let code): return path + " · " + String(cString: strerror(code))
        case .conflict(let name): return t("检测到其他交互式 Hook，请使用仅监控模式", "Another interactive hook is present. Use observation only") + " · " + name
        case .unavailable: return t("Island 未运行或连接已中断", "Island is offline or disconnected")
        case .busy: return t("Island 已在此目录运行", "Island already runs in this profile")
        case .tooLarge: return t("输入内容过大", "Input exceeds size limit")
        case .timedOut: return t("连接已超时", "Connection timed out")
        }
    }
}

enum IntegrationFiles {
    static let limit = 1 << 20

    static func ownedDirectory(_ url: URL, create: Bool = true, requirePrivate: Bool = false) throws {
        if create {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & (requirePrivate ? 0o077 : 0o022) == 0
        else { throw IntegrationError.unsafePath(url.path) }
    }

    static func read(_ url: URL, limit: Int = limit) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd == -1 {
            if errno == ENOENT { return nil }
            throw IntegrationError.io(url.path, errno)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else { throw IntegrationError.unsafePath(url.path) }
        guard info.st_size >= 0, info.st_size <= limit else { throw IntegrationError.tooLarge }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw IntegrationError.tooLarge }
        return data
    }

    /// Replace a regular user-owned file only when the expected version is
    /// still present. A new file is installed exclusively, never over a link.
    static func write(_ data: Data, to url: URL, replacing prior: Data?, mode: mode_t = 0o600) throws {
        let parent = url.deletingLastPathComponent()
        try ownedDirectory(parent)
        let temporary = parent.appendingPathComponent(".island-\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        guard fd >= 0 else { throw IntegrationError.io(temporary.path, errno) }
        defer {
            close(fd)
            unlink(temporary.path)
        }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        guard fchmod(fd, mode) == 0, fsync(fd) == 0 else { throw IntegrationError.io(url.path, errno) }
        let maxSize = max(prior?.count ?? 0, limit)
        guard try read(url, limit: maxSize) == prior else { throw IntegrationError.changed(url.path) }
        if prior == nil {
            guard renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 else { throw IntegrationError.io(url.path, errno) }
        } else {
            guard rename(temporary.path, url.path) == 0 else { throw IntegrationError.io(url.path, errno) }
        }
    }

    static func delete(_ url: URL, matching old: Data) throws {
        try ownedDirectory(url.deletingLastPathComponent(), create: false)
        guard try read(url, limit: max(limit, old.count)) == old else { throw IntegrationError.changed(url.path) }
        guard unlink(url.path) == 0 else { throw IntegrationError.io(url.path, errno) }
    }

    static func lock(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDWR | O_NOFOLLOW | O_CREAT | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw IntegrationError.io(url.path, errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw IntegrationError.unsafePath(url.path)
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw IntegrationError.busy
        }
        return fd
    }

    static func json(_ object: Any, pretty: Bool = false) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else { throw IntegrationError.invalid("JSON") }
        let options: JSONSerialization.WritingOptions = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return try JSONSerialization.data(withJSONObject: object, options: options)
    }

    static func text(_ object: Any, pretty: Bool = false) -> String {
        (try? String(decoding: json(object, pretty: pretty), as: UTF8.self)) ?? "{}"
    }
}
