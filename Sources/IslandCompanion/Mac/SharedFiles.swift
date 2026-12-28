#if os(macOS)
import Foundation
import Darwin
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers
import IslandCore

enum PhonePrivacy {
    private static let patterns: [NSRegularExpression] = [
        #"(?i)-----BEGIN [^\n]*PRIVATE KEY-----"#,
        #"(?i)\b(?:bearer|basic)\s+[a-z0-9_.+/=-]{6,}"#,
        #"(?i)(?:api[_-]?key|password|passwd|auth[_-]?token|refresh[_-]?token|access[_-]?token|private[_-]?key|secret|session[_-]?cookie|authorization)\s*['"]?\s*[=:]\s*\S+"#,
        #"\b(?:sk-(?:proj-|ant-)?[A-Za-z0-9_-]{14,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{12,}|AKIA[A-Z0-9]{16}|xox[baprs]-[A-Za-z0-9-]{12,})\b"#,
        #"(?i)[a-z]{2,12}://[^\s:/@]+:[^\s/@]+@"#,
        #"(?i)(?:[?&](?:token|key|secret|auth|access_token|api_key)=)[^\s&#]{4,}"#,
        #"\beyJ[a-zA-Z0-9_-]{8,}\.[a-zA-Z0-9_-]{8,}\.[a-zA-Z0-9_-]{8,}"#
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    static func sensitive(_ value: String) -> Bool {
        let range = NSRange(value.startIndex..., in: value)
        return patterns.contains { $0.firstMatch(in: value, range: range) != nil }
    }

    static func safe(_ value: String, limit: Int) -> String {
        if value.isEmpty { return "" }
        let prefix = String(value.unicodeScalars.prefix(limit + 200))
        if sensitive(prefix) { return "••••" }
        let clean = prefix.unicodeScalars.filter {
            ($0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)) && $0.properties.generalCategory != .format
        }
        return String(String.UnicodeScalarView(clean.prefix(limit))) + (clean.count > limit ? "…" : "")
    }
}

struct SharedProject: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let path: String
    let inode: UInt64
    let device: Int32
    var name: String { (path as NSString).lastPathComponent }

    init(_ folder: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        guard folder.isFileURL, let path = Self.canonical(folder.path), let base = Self.canonical(home.path),
              path != "/", path != base, !base.hasPrefix(path + "/"),
              !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }),
              !(["/System", "/Library", "/bin", "/sbin", "/usr", "/etc", "/private/etc", "/private/var/db", base + "/Library"] as [String]).contains(where: { path == $0 || path.hasPrefix($0 + "/") })
        else { throw CompanionFailure.invalidFolder }
        var original = stat()
        var info = stat()
        var volume = statfs()
        guard lstat(folder.path, &original) == 0, original.st_mode & S_IFMT == S_IFDIR,
              lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_flags & UInt32(UF_HIDDEN) == 0,
              statfs(path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw CompanionFailure.invalidFolder }
        self.id = UUID()
        self.path = path
        self.inode = info.st_ino
        self.device = info.st_dev
    }

    static func canonical(_ path: String) -> String? {
        guard !path.contains("\0"), let value = realpath(path, nil) else { return nil }
        defer { free(value) }
        return String(cString: value)
    }
}

struct DocumentPermit: Equatable, Sendable {
    let document: PhoneDocument
    let project: SharedProject
    let relative: String
    let inode: UInt64
    let modified: timespec
    let changed: timespec

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.document == rhs.document && lhs.project == rhs.project && lhs.relative == rhs.relative &&
            lhs.inode == rhs.inode && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec &&
            lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }

    func unchanged(_ info: stat) -> Bool {
        info.st_ino == inode && info.st_size == document.size && modified.tv_sec == info.st_mtimespec.tv_sec &&
            modified.tv_nsec == info.st_mtimespec.tv_nsec && changed.tv_sec == info.st_ctimespec.tv_sec &&
            changed.tv_nsec == info.st_ctimespec.tv_nsec
    }
}

enum CompanionFiles {
    private static let textFormats: Set<String> = [
        "md","txt","swift","m","h","mm","c","cpp","cc","hpp","rs","go","java","kt","py","js","jsx","ts","tsx",
        "vue","css","scss","less","html","sql","json","yaml","yml","xml","csv","rb","toml","diff","patch","sh"
    ]
    private static let imageFormats: Set<String> = ["png","jpg","jpeg","webp","heic","heif","gif"]
    private static let blockedWords = [
        "credential","secret","password","passwd","keychain","privatekey","private_key","api_key","apikey","token",
        "id_rsa","id_ed25519","id_dsa","auth.json","login","oauth","cookie","sessionstorage","localstorage",
        "account","ssh_config","backup","recovery","private-key","keypair","key_pair","bearer","keystore",
        "identity","certificate","provision","vault","secrets","authdata","securenotes"
    ]
    private static let deniedNames: Set<String> = [
        "library","config","settings","config.json","settings.json","config.yaml","config.yml","env","keys",
        "private","node_modules","keychains","passwords","secrets","auth","ssh","sessions","credentials","secret"
    ]
    private static let markdown = try? NSRegularExpression(pattern: #"\[[^\]\n]{0,200}\]\(([^)\n]{1,1500})\)"#)

    private static func validPart(_ part: String) -> Bool {
        let value = part.lowercased()
        return !part.hasPrefix(".") && !part.isEmpty && !part.contains("/") && !part.contains("\\") &&
            part.utf8.count <= 255 && !part.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format } &&
            !deniedNames.contains(value) && !blockedWords.contains(where: value.contains)
    }

    private static func kind(_ name: String) -> PhoneDocument.Kind? {
        let suffix = (name as NSString).pathExtension.lowercased()
        if textFormats.contains(suffix) { return .text }
        if imageFormats.contains(suffix) { return .image }
        if suffix == "pdf" { return .pdf }
        return nil
    }

    static func references(_ event: IslandEvent) -> [String] {
        guard event.metadata["remote"] == nil, !["ssh", "demo", "custom"].contains(event.metadata["source"] ?? "") else { return [] }
        var paths: [String] = []
        if let value = event.metadata["files"], value.utf8.count <= 64 * 1024,
           let list = try? JSONDecoder().decode([String].self, from: Data(value.utf8)) {
            paths.append(contentsOf: list.prefix(32))
        }
        let text = String(event.message.unicodeScalars.prefix(10_000))
        for match in markdown?.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(24) ?? [] {
            guard let range = Range(match.range(at: 1), in: text) else { continue }
            let target = String(text[range])
            if target.hasPrefix("file:///"), let url = URL(string: target), url.isFileURL { paths.append(url.path) }
            else if !target.contains("://"), let decoded = target.removingPercentEncoding { paths.append(decoded) }
        }
        return paths
    }

    static func permits(event: IslandEvent, projects: [SharedProject], prior: [DocumentPermit] = []) -> [DocumentPermit] {
        guard !projects.isEmpty, event.cwd.hasPrefix("/"), !event.cwd.contains("\0"),
              let cwd = SharedProject.canonical(event.cwd) else { return [] }
        var result = [DocumentPermit]()
        var seen = Set<String>()
        for reference in references(event) {
            guard reference.utf8.count <= 1800, !reference.contains("\0"), !reference.contains("\\"),
                  !reference.split(separator: "/").contains(where: { $0 == ".." || $0 == "." || $0.hasPrefix(".") }),
                  !reference.hasPrefix("~"), !reference.contains("://") else { continue }
            var full = reference.hasPrefix("/") ? reference : cwd + "/" + reference
            // Normalize only the system temporary directory alias. Do not resolve links in a candidate file.
            if full.hasPrefix("/var/") || full.hasPrefix("/tmp/") { full = "/private" + full }
            guard seen.insert(full).inserted, full.hasPrefix(cwd + "/"),
                  let project = projects.first(where: { full.hasPrefix($0.path + "/") }),
                  let name = full.split(separator: "/").last.map(String.init),
                  let kind = kind(name), validPart(name) else { continue }
            let relative = String(full.dropFirst(project.path.count + 1))
            guard let item = try? withFile(project: project, relative: relative, kind: kind, { _, info in
                if let existing = prior.first(where: { $0.project == project && $0.relative == relative && $0.unchanged(info) }) {
                    return existing
                }
                let doc = PhoneDocument(id: UUID(), name: name, kind: kind, size: Int(info.st_size))
                return DocumentPermit(document: doc, project: project, relative: relative, inode: info.st_ino,
                                      modified: info.st_mtimespec, changed: info.st_ctimespec)
            }) else { continue }
            result.append(item)
            if result.count == 16 { break }
        }
        return result
    }

    private static func withFile<T>(project: SharedProject, relative: String, kind: PhoneDocument.Kind,
                                    _ body: (Int32, stat) throws -> T) throws -> T {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count <= 28, components.allSatisfy(validPart), let name = components.last,
              Self.kind(name) == kind else { throw CompanionFailure.fileUnavailable }
        let directoryFlags = O_DIRECTORY | O_CLOEXEC | O_RDONLY | O_NOFOLLOW | O_NONBLOCK
        var dir = Darwin.open(project.path, directoryFlags)
        guard dir >= 0 else { throw CompanionFailure.fileUnavailable }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_ino == project.inode, info.st_dev == project.device,
              info.st_uid == getuid(), info.st_flags & UInt32(UF_HIDDEN) == 0 else { throw CompanionFailure.fileUnavailable }
        for part in components.dropLast() {
            let child = openat(dir, part, directoryFlags)
            guard child >= 0 else { throw CompanionFailure.fileUnavailable }
            close(dir)
            dir = child
            guard fstat(dir, &info) == 0, info.st_dev == project.device, info.st_flags & UInt32(UF_HIDDEN) == 0 else {
                throw CompanionFailure.fileUnavailable
            }
        }
        let fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CompanionFailure.fileUnavailable }
        defer { close(fd) }
        let maxBytes = kind == .text ? 192 * 1024 : 8 * 1024 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_flags & UInt32(UF_HIDDEN) == 0, info.st_dev == project.device, info.st_nlink == 1,
              info.st_size > 0 && info.st_size <= maxBytes else { throw CompanionFailure.fileUnavailable }
        return try body(fd, info)
    }

    static func preview(_ permit: DocumentPermit) throws -> PhonePreview {
        let document = permit.document
        let data: Data = try withFile(project: permit.project, relative: permit.relative, kind: document.kind) { fd, info in
            guard permit.unchanged(info) else { throw CompanionFailure.changed }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            guard let data = try file.read(upToCount: document.size), data.count == document.size else { throw CompanionFailure.fileUnavailable }
            var after = stat()
            guard fstat(fd, &after) == 0 && permit.unchanged(after) && after.st_nlink == 1 else { throw CompanionFailure.changed }
            return data
        }
        let result: Data
        switch document.kind {
        case .text:
            guard !data.contains(0), let text = String(data: data, encoding: .utf8), !PhonePrivacy.sensitive(text) else {
                throw CompanionFailure.fileUnavailable
            }
            result = data
        case .image:
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1800,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let type = CGImageSourceGetType(source) as String?, UTType(type)?.conforms(to: .image) == true,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                  let height = properties[kCGImagePropertyPixelHeight] as? NSNumber, width.doubleValue * height.doubleValue <= 96_000_000,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else { throw CompanionFailure.fileUnavailable }
            result = try jpeg(image)
        case .pdf:
            guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider), !document.isEncrypted,
                  let page = document.page(at: 1) else { throw CompanionFailure.fileUnavailable }
            let box = page.getBoxRect(.cropBox)
            guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { throw CompanionFailure.fileUnavailable }
            let scale = min(1800 / max(box.width, box.height), 3)
            let frame = CGRect(x: 0, y: 0, width: max(1, min(1800, box.width * scale)),
                               height: max(1, min(1800, box.height * scale)))
            guard let canvas = CGContext(data: nil, width: Int(frame.width), height: Int(frame.height), bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw CompanionFailure.fileUnavailable }
            canvas.setFillColor(CGColor(gray: 1, alpha: 1))
            canvas.fill(frame)
            canvas.concatenate(page.getDrawingTransform(.cropBox, rect: frame, rotate: 0, preserveAspectRatio: true))
            canvas.drawPDFPage(page)
            guard let image = canvas.makeImage() else { throw CompanionFailure.fileUnavailable }
            result = try jpeg(image)
        }
        guard result.count <= 2 * 1024 * 1024 else { throw CompanionFailure.tooLarge }
        return PhonePreview(file: document, bytes: result)
    }

    /// Re-encode only raster pixels. Original EXIF and embedded PDF actions never cross the link.
    private static func jpeg(_ image: CGImage) throws -> Data {
        let buffer = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CompanionFailure.fileUnavailable
        }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw CompanionFailure.fileUnavailable }
        return buffer as Data
    }
}
#endif
