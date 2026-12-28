import Darwin
import Foundation
import IslandCore

/// Only a confirmed settings action may append to an existing, user-owned kitty.conf.
/// Do not follow includes, rewrite an existing policy, or enable a network listener.
struct KittyJumpConfiguration {
    enum Status: Equatable {
        case unavailable, manual, available(FileStamp), managed(FileStamp)
    }

    enum ConfigurationError: LocalizedError {
        case changed
        var errorDescription: String? {
            IslandText.t("配置或权限已变化。请重新检查 Kitty 设置。",
                         "The configuration or permissions changed. Review Kitty settings again.")
        }
    }

    static let lines = """
    allow_remote_control socket-only
    listen_on unix:${HOME}/.island/kitty-{kitty_pid}.sock
    """
    private static let marker = "# Island Kitty focus"
    private static let block = Data(("\n" + marker + "\n" + lines + "\n# End Island Kitty focus\n").utf8)
    private static let limit = 1024 * 1024
    let home: URL
    var file: URL { home.appendingPathComponent(".config/kitty/kitty.conf") }
    private var socketRoot: URL { home.appendingPathComponent(".island") }

    private func safeDirectory(_ path: URL, privateOnly: Bool = false) -> Bool {
        var info = stat()
        return lstat(path.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR &&
            info.st_uid == getuid() && info.st_mode & (privateOnly ? 0o077 : 0o022) == 0
    }

    func status() -> Status {
        guard safeDirectory(home.appendingPathComponent(".config")),
              safeDirectory(file.deletingLastPathComponent()),
              let stamp = FileStamp(file) else { return .unavailable }
        guard stamp.owner == getuid(), stamp.mode & 0o022 == 0, stamp.size <= Self.limit,
              let handle = LocalFile.openRead(file, stamp: stamp) else { return .manual }
        defer { try? handle.close() }
        return inspect(handle, expected: stamp)
    }

    private func inspect(_ handle: FileHandle, expected: FileStamp) -> Status {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_nlink == 1,
              FileStamp(info) == expected, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o022 == 0, expected.size <= Self.limit else { return .manual }
        let data: Data
        do {
            try handle.seek(toOffset: 0)
            data = try handle.read(upToCount: Self.limit + 1) ?? Data()
        } catch { return .manual }
        guard data.count == expected.size, let text = String(data: data, encoding: .utf8),
              !text.contains("\0") else { return .manual }
        // Removal remains possible if the socket directory later changes permissions.
        if data.suffix(Self.block.count) == Self.block { return .managed(expected) }
        guard safeDirectory(socketRoot, privateOnly: true),
              socketRoot.path.utf8.count + "/kitty-2147483647.sock".utf8.count < 104,
              !text.contains(Self.marker), data.count + Self.block.count <= Self.limit else { return .manual }
        for line in text.split(whereSeparator: \.isNewline) {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.isEmpty || value.hasPrefix("#") { continue }
            let directive = value.prefix { !$0.isWhitespace && $0 != "=" }.lowercased()
            if directive.contains("remote_control") || directive == "listen_on" || directive.hasSuffix("include")
                || value.hasPrefix("\\") || value.hasSuffix("\\") { return .manual }
        }
        return .available(expected)
    }

    /// Revalidate the preview and the locked file. Undo truncates only an unchanged
    /// exact suffix, preserving every pre-existing byte and the file's permissions.
    func apply(_ preview: Status, confirmed: Bool) throws {
        guard confirmed, status() == preview else { throw ConfigurationError.changed }
        let stamp: FileStamp
        switch preview {
        case .available(let expected), .managed(let expected): stamp = expected
        default: throw ConfigurationError.changed
        }
        let descriptor = Darwin.open(file.path, O_RDWR | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw ConfigurationError.changed }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0, inspect(handle, expected: stamp) == preview,
              FileStamp(file) == stamp else { throw ConfigurationError.changed }
        if case .managed = preview {
            try handle.truncate(atOffset: UInt64(stamp.size) - UInt64(Self.block.count))
        } else {
            try handle.write(contentsOf: Self.block)
        }
        try handle.synchronize()
    }
}
