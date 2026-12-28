import Foundation
import AppKit
import CryptoKit

struct SoundAsset: Codable, Identifiable, Equatable {
    let id: String
    let label: String
    let file: String
}

struct SoundPack: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var sounds: [String: [SoundAsset]]
}

/// Local, short UI feedback. No music files, samples or audio assets are bundled.
enum PixelSound {
    static func data(for event: SoundEvent) -> Data {
        let tone: (Double, Double, Double, Double)
        switch event {
        case .sessionStart: tone = (440, 700, 0.11, 0.27)
        case .taskAcknowledge: tone = (720, 520, 0.06, 0.2)
        case .taskComplete: tone = (730, 1250, 0.16, 0.32)
        case .taskError: tone = (390, 125, 0.23, 0.44)
        case .inputRequired: tone = (810, 785, 0.19, 0.21)
        case .idleReminder: tone = (530, 445, 0.16, 0.16)
        case .resourceLimit: tone = (330, 265, 0.15, 0.39)
        case .userSpam: tone = (600, 250, 0.10, 0.5)
        case .usageWarning: tone = (536, 348, 0.21, 0.3)
        case .usageReset: tone = (486, 922, 0.22, 0.18)
        }
        let sampleRate = 24_000
        let frameCount = Int(Double(sampleRate) * tone.2)
        var data = Data()
        func ascii(_ text: String) { data.append(Data(text.utf8)) }
        func append<T: FixedWidthInteger>(_ x: T) {
            var value = x.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        ascii("RIFF"); append(UInt32(36 + frameCount * 2)); ascii("WAVEfmt ")
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        ascii("data"); append(UInt32(frameCount * 2))
        var phase = 0.0
        var smooth = 0.0
        for sample in 0..<frameCount {
            let t = Double(sample) / Double(frameCount)
            let hz = tone.0 + (tone.1 - tone.0) * pow(t, 0.65)
            phase += hz / Double(sampleRate)
            phase -= floor(phase)
            let pulse = phase < tone.3 ? 1.0 - tone.3 : -tone.3
            smooth += 0.46 * (pulse - smooth)
            let envelope = min(1, t * 28) * pow(1 - t, 1.5)
            let gap = event == .inputRequired && (0.38...0.49).contains(t) ? 0.0 : 1.0
            append(Int16(smooth * envelope * gap * 17_000))
        }
        return data
    }
}

struct SoundLibrary {
    let directory: URL
    private let fm = FileManager.default
    private static let allowed = Set(["wav", "aiff", "aif", "mp3", "m4a", "caf", "aac", "flac"])
    private static let maximumBytes = 20 * 1024 * 1024
    init(root: URL) { directory = root.appendingPathComponent("sounds", isDirectory: true) }

    func assets() -> [SoundAsset] {
        let path = directory.appendingPathComponent("custom")
        let files = (try? fm.contentsOfDirectory(at: path, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)) ?? []
        return files.filter { Self.allowed.contains($0.pathExtension.lowercased()) && regular($0) }
            .map { SoundAsset(id: "custom:" + $0.lastPathComponent, label: String($0.deletingPathExtension().lastPathComponent.dropFirst(37)),
                              file: "custom/" + $0.lastPathComponent) }
            .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    func packs() -> [SoundPack] {
        let path = directory.appendingPathComponent("packs")
        let files = (try? fm.contentsOfDirectory(at: path, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return files.compactMap { dir in
            let url = dir.appendingPathComponent("pack.json")
            guard Self.validID(dir.lastPathComponent), regular(url),
                  let bytes = try? Data(contentsOf: url), bytes.count <= 1_048_576,
                  let pack = try? JSONDecoder().decode(SoundPack.self, from: bytes),
                  pack.id == dir.lastPathComponent else { return nil }
            return pack
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    static func validID(_ id: String) -> Bool {
        id.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_-]{0,100}\z"#, options: .regularExpression) != nil
    }

    private func regular(_ url: URL) -> Bool {
        let attributes = try? fm.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType == .typeRegular
    }

    func location(_ asset: SoundAsset) -> URL? {
        let url = directory.appendingPathComponent(asset.file).resolvingSymlinksInPath().standardizedFileURL
        let root = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard url.path.hasPrefix(root), regular(url), Self.allowed.contains(url.pathExtension.lowercased()) else { return nil }
        return url
    }

    @discardableResult
    func addFile(_ source: URL) throws -> SoundAsset {
        let file = source.lastPathComponent
        guard Self.allowed.contains(source.pathExtension.lowercased()), file.utf8.count < 200 else { throw UsageFailure.invalid }
        let raw = try bytes(source, max: Self.maximumBytes)
        let folder = directory.appendingPathComponent("custom")
        try UsageFiles.makePrivate(folder)
        let name = UUID().uuidString + "-" + file
        try raw.write(to: folder.appendingPathComponent(name), options: .atomic)
        return SoundAsset(id: "custom:" + name, label: source.deletingPathExtension().lastPathComponent, file: "custom/" + name)
    }

    func remove(_ asset: SoundAsset) throws {
        guard assets().contains(asset), let url = location(asset) else { throw UsageFailure.invalid }
        try fm.removeItem(at: url)
    }

    func remove(_ pack: SoundPack) throws {
        guard packs().contains(pack), Self.validID(pack.id) else { throw UsageFailure.invalid }
        let path = directory.appendingPathComponent("packs").appendingPathComponent(pack.id)
        guard (try fm.attributesOfItem(atPath: path.path))[.type] as? FileAttributeType == .typeDirectory else { throw UsageFailure.invalid }
        try fm.removeItem(at: path)
    }

    private func bytes(_ url: URL, max: Int) throws -> Data {
        guard regular(url), let size = try fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
              (1...max).contains(size.intValue) else { throw UsageFailure.invalid }
        let data = try Data(contentsOf: url)
        guard data.count <= max else { throw UsageFailure.invalid }
        return data
    }

    func importPack(_ input: URL) throws -> SoundPack {
        if input.pathExtension.lowercased() == "zip" {
            let file = input.standardizedFileURL
            let listing = try archive(["-Z1", file.path], max: 1_048_576)
            let entries = String(decoding: listing, as: UTF8.self).split(separator: "\n").map(String.init)
            let manifests = entries.filter { ($0 == "openpeon.json" || $0.hasSuffix("/openpeon.json")) && !$0.contains("__MACOSX/") }
            guard manifests.count == 1, let manifest = manifests.first, Self.safePath(manifest) else { throw UsageFailure.invalid }
            let prefix = String(manifest.dropLast("openpeon.json".count))
            let data = try archive(["-p", file.path, manifest], max: 1_048_576)
            return try install(data) { path in
                guard entries.contains(prefix + path) else { throw UsageFailure.invalid }
                return try archive(["-p", file.path, prefix + path], max: Self.maximumBytes)
            }
        }
        let base = input.resolvingSymlinksInPath().standardizedFileURL
        let data = try bytes(base.appendingPathComponent("openpeon.json"), max: 1_048_576)
        return try install(data) { path in
            let file = base.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
            guard file.path.hasPrefix(base.path + "/") else { throw UsageFailure.invalid }
            return try bytes(file, max: Self.maximumBytes)
        }
    }

    static func safePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix("-") &&
        !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == ".." || $0 == "." || $0.isEmpty }) &&
        path.rangeOfCharacter(from: CharacterSet(charactersIn: "\\[]*?").union(.controlCharacters)) == nil
    }

    private func archive(_ arguments: [String], max: Int) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        var result = Data()
        defer {
            try? pipe.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        while let chunk = try pipe.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard result.count + chunk.count <= max else { throw UsageFailure.invalid }
            result.append(chunk)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UsageFailure.invalid }
        return result
    }

    private func install(_ manifest: Data, load: (String) throws -> Data) throws -> SoundPack {
        typealias Object = [String: Any]
        guard let raw = try JSONSerialization.jsonObject(with: manifest) as? Object, let name = raw["name"] as? String,
              Self.validID(name), let categories = raw["categories"] as? [String: Object] else { throw UsageFailure.invalid }
        let title = raw["display_name"] as? String ?? name
        let packs = directory.appendingPathComponent("packs")
        try UsageFiles.makePrivate(packs)
        let staging = packs.appendingPathComponent("." + UUID().uuidString)
        try UsageFiles.makePrivate(staging)
        defer { try? fm.removeItem(at: staging) }
        var pack = SoundPack(id: name, title: String(title.prefix(120)), sounds: [:])
        var locations: [String: String] = [:]
        var total = 0
        for (category, entry) in categories {
            guard SoundEvent.allCases.contains(where: { $0.cesp == category }), let list = entry["sounds"] as? [Object] else { continue }
            for sound in list.prefix(100) {
                guard let path = sound["file"] as? String, Self.safePath(path), path.hasPrefix("sounds/") else { throw UsageFailure.invalid }
                let suffix = (path as NSString).pathExtension.lowercased()
                guard Self.allowed.contains(suffix) else { continue }
                let local: String
                if let saved = locations[path] { local = saved }
                else {
                    let bytes = try load(path)
                    total += bytes.count
                    guard total <= 128 * 1024 * 1024, locations.count < 500, !bytes.isEmpty else { throw UsageFailure.invalid }
                    if let expected = sound["sha256"] as? String {
                        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                        guard expected.lowercased() == hash else { throw UsageFailure.invalid }
                    }
                    local = UUID().uuidString + "." + suffix
                    try bytes.write(to: staging.appendingPathComponent(local), options: .atomic)
                    locations[path] = local
                }
                let label = sound["label"] as? String ?? (path as NSString).lastPathComponent
                pack.sounds[category, default: []].append(.init(id: name + ":" + local, label: String(label.prefix(100)), file: "packs/\(name)/\(local)"))
            }
        }
        guard !pack.sounds.isEmpty else { throw UsageFailure.invalid }
        try JSONEncoder().encode(pack).write(to: staging.appendingPathComponent("pack.json"), options: .atomic)
        let target = packs.appendingPathComponent(name)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: staging)
        } else { try fm.moveItem(at: staging, to: target) }
        return pack
    }
}

@MainActor final class SoundPlayer {
    private var active: [NSSound] = []
    private var previous: [String: String] = [:]
    private var lastPlayed = Date.distantPast
    private let library: SoundLibrary
    init(root: URL) { library = .init(root: root) }

    @discardableResult
    func play(_ event: SoundEvent, preferences p: UsagePreferences, preview: Bool = false) -> Bool {
        guard preview || (!p.soundMuted() && Date().timeIntervalSince(lastPlayed) > 0.35) else { return false }
        let selected = p.eventSounds[event.rawValue] ?? "theme"
        let audio: NSSound?
        if selected == "off" { return false }
        if selected.hasPrefix("system:") {
            audio = NSSound(named: NSSound.Name(String(selected.dropFirst(7))))?.copy() as? NSSound
        } else if selected.hasPrefix("custom:") {
            guard let item = library.assets().first(where: { $0.id == selected }), let file = library.location(item) else { return false }
            audio = NSSound(contentsOf: file, byReference: false)
        } else if selected == "theme", p.soundTheme != "builtin",
                  let pack = library.packs().first(where: { $0.id == p.soundTheme }),
                  let list = pack.sounds[event.cesp], !list.isEmpty {
            let choices = list.filter { $0.id != previous[event.cesp] }
            guard let choice = (choices.isEmpty ? list : choices).randomElement(), let file = library.location(choice) else { return false }
            previous[event.cesp] = choice.id
            audio = NSSound(contentsOf: file, byReference: false)
        } else {
            audio = NSSound(data: PixelSound.data(for: event))
        }
        guard let audio else { return false }
        active.removeAll { !$0.isPlaying }
        if active.count >= 3 { active.removeFirst().stop() }
        audio.volume = Float(min(1, max(0, p.volume)))
        active.append(audio)
        lastPlayed = Date()
        return audio.play()
    }

    func stop() { active.forEach { $0.stop() }; active.removeAll() }
}
