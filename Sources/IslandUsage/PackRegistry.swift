import Foundation
import CryptoKit

struct PackRegistryItem: Codable, Identifiable, Sendable {
    let name: String
    let display_name: String
    let language: String?
    let license: String?
    let source_repo: String
    let source_ref: String
    let source_path: String?
    let manifest_sha256: String
    let sound_count: Int?
    let total_size_bytes: Int?
    let tags: [String]?
    let description: String?
    var id: String { name }

    var webLink: URL { URL(string: "https://openpeon.com/packs")!.appendingPathComponent(name) }

    static func index() async throws -> [Self] {
        let url = URL(string: "https://peonping.github.io/registry/index.json")!
        let response = try await UsageTransport.shared.fetch(URLRequest(url: url), limit: 8_388_608)
        guard response.status == 200, let raw = try JSONSerialization.jsonObject(with: response.bytes) as? [String: Any],
              let list = raw["packs"] as? [[String: Any]] else { throw UsageFailure.invalid }
        return list.prefix(5000).compactMap {
            guard let item = try? JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: $0)),
                  SoundLibrary.validID(item.name) else { return nil }
            return item
        }
    }

    private func isSoundEffect(_ label: String) -> Bool {
        label.range(of: #"(?i)\b(music|songs?|melody|soundtrack|ost|theme song|lyrics|bgm)\b|音乐|歌曲|旋律|主题曲"#,
                    options: .regularExpression) == nil
    }

    var canInstall: Bool {
        let permitted = ["CC0-1.0", "CC0", "CC-BY-4.0", "MIT"]
        guard let license, permitted.contains(license), manifest_sha256.count == 64,
              source_repo.range(of: #"^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+\z"#, options: .regularExpression) != nil,
              SoundLibrary.safePath(source_repo), SoundLibrary.safePath(source_ref),
              (source_path ?? "").isEmpty || source_path == "." || SoundLibrary.safePath(source_path ?? "") else { return false }
        let name = [display_name, description ?? "", tags?.joined(separator: " ") ?? ""].joined(separator: " ")
        return (total_size_bytes ?? 0) <= 128 * 1024 * 1024 && isSoundEffect(name)
    }

    func install(to library: SoundLibrary) async throws -> SoundPack {
        guard canInstall else { throw UsageFailure.invalid }
        let fm = FileManager.default
        var base = URL(string: "https://raw.githubusercontent.com")!.appendingPathComponent(source_repo).appendingPathComponent(source_ref)
        if let path = source_path, !path.isEmpty, path != "." { base.appendPathComponent(path) }
        let folder = fm.temporaryDirectory.appendingPathComponent("island-cesp-" + UUID().uuidString)
        try UsageFiles.makePrivate(folder)
        defer { try? fm.removeItem(at: folder) }
        let manifest = try await UsageTransport.shared.fetch(URLRequest(url: base.appendingPathComponent("openpeon.json")))
        let hash = SHA256.hash(data: manifest.bytes).map { String(format: "%02x", $0) }.joined()
        guard manifest.status == 200, hash == manifest_sha256.lowercased(),
              let raw = try JSONSerialization.jsonObject(with: manifest.bytes) as? [String: Any],
              raw["name"] as? String == name,
              let categories = raw["categories"] as? [String: [String: Any]] else { throw UsageFailure.invalid }
        try manifest.bytes.write(to: folder.appendingPathComponent("openpeon.json"))
        var total = 0
        var seen: Set<String> = []
        for (category, item) in categories where SoundEvent.allCases.contains(where: { $0.cesp == category }) {
            guard let sounds = item["sounds"] as? [[String: Any]] else { continue }
            for sound in sounds {
                try Task.checkCancellation()
                guard let path = sound["file"] as? String, SoundLibrary.safePath(path), path.hasPrefix("sounds/"),
                      isSoundEffect(path + " " + (sound["label"] as? String ?? "")),
                      ["wav", "mp3", "aiff", "m4a", "flac"].contains((path as NSString).pathExtension.lowercased()) else { throw UsageFailure.invalid }
                if !seen.insert(path).inserted { continue }
                guard seen.count <= 256 else { throw UsageFailure.invalid }
                let url = base.appendingPathComponent(path)
                let destination = folder.appendingPathComponent(path)
                let response = try await UsageTransport.shared.fetch(URLRequest(url: url), limit: 20 * 1024 * 1024)
                total += response.bytes.count
                guard response.status == 200, total <= 128 * 1024 * 1024 else { throw UsageFailure.invalid }
                try UsageFiles.makePrivate(destination.deletingLastPathComponent())
                try response.bytes.write(to: destination, options: .atomic)
            }
        }
        return try library.importPack(folder)
    }
}
