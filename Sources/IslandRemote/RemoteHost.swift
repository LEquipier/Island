import Foundation
import IslandCore

func rt(_ zh: String, _ en: String) -> String { IslandText.t(zh, en) }

struct RemoteIssue: LocalizedError {
    let message: String
    init(_ description: String) { message = description }
    var errorDescription: String? { message }
}

struct RemoteHost: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var alias = ""
    var container: String?
    var host = ""
    var username = ""
    var port = 0
    var identity = ""
    var proxy = ""
    var manual = false
    var autoUpdate = true
    var observeOnly = false
    var selected: [String] = []
    var codexHomes: [String] = []
    var remoteUsage = false
    var configured = false
    // A helper upload may have succeeded even if the hook acknowledgement was lost.
    var setupPending: Bool?
    var hasRemoteSetup: Bool { configured || setupPending == true }
    var connected = false
    var deployed = ""
    var platform = ""
    var detected: [String] = []
    var address: String { username.isEmpty ? host : username + "@" + host }
    var label: String { alias.nonempty ?? (container.map { $0 + " · " + address } ?? address) }
    var fingerprint: String { "\(address)|\(port)|\(proxy)|\(container ?? "")" }
    var formAddress: String {
        let quoted = host.contains(":") ? "[\(host)]" : host
        return (username.isEmpty ? "" : username + "@") + quoted + (port == 0 ? "" : ":\(port)")
    }
    static func parse(_ address: String, base: RemoteHost = .init()) throws -> Self {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.utf8.count <= 384,
            raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil, !raw.contains("%"),
            let parts = URLComponents(string: raw.hasPrefix("ssh://") ? raw : "ssh://" + raw),
            parts.scheme == "ssh", let host = parts.host, !host.isEmpty, parts.password == nil,
            parts.path.isEmpty || parts.path == "/", parts.fragment == nil, parts.query == nil
        else {
            throw RemoteIssue(rt("请输入主机名或 user@host:port。", "Enter a host name or user@host:port."))
        }
        var result = base
        result.host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        result.username = parts.user ?? ""
        result.port = parts.port ?? 0
        if parts.port == 0 { throw RemoteIssue(rt("端口无效。", "Invalid port.")) }
        try result.validate()
        return result
    }
    func validate() throws {
        func matches(_ text: String, _ regex: String) -> Bool {
            text.range(of: regex, options: .regularExpression) != nil
        }
        guard matches(host, #"^[a-zA-Z0-9_:][a-zA-Z0-9_.:-]*\z"#),
            username.isEmpty || matches(username, #"^[a-zA-Z0-9_][a-zA-Z0-9_.-]*\z"#),
            0...65535 ~= port, !host.contains(".."), alias.count <= 96,
            proxy.isEmpty || matches(proxy, #"^[a-zA-Z0-9_][a-zA-Z0-9_@.:-]*\z"#),
            !identity.contains("\0") && (identity.isEmpty || identity.hasPrefix("/") || identity.hasPrefix("~/"))
        else {
            throw RemoteIssue(rt("检查主机、SSH 用户名、端口或跳板机。", "Check the host, user, port or jump host."))
        }
        if let container, !matches(container, #"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z"#) {
            throw RemoteIssue(rt("请填写有效的容器名。", "Enter a valid container name."))
        }
        if !codexHomes.allSatisfy({ $0.hasPrefix("/") && !$0.contains("/../") && !$0.contains("\0") && $0.count <= 512 }
        ) {
            throw RemoteIssue(rt("Codex 目录需要使用远端绝对路径。", "Use absolute remote paths for Codex directories."))
        }
    }
    func invocation(_ command: String, ssh: URL) throws -> (URL, [String]) {
        try validate()
        guard let container else { return (ssh, try arguments(for: command)) }
        if host == "local-docker" {
            let paths = [
                "/usr/local/bin/docker", "/opt/homebrew/bin/docker",
                "/Applications/Docker.app/Contents/Resources/bin/docker",
            ]
            guard let file = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                throw RemoteIssue(rt("未找到 Docker CLI。", "Docker CLI is not installed."))
            }
            return (URL(fileURLWithPath: file), ["exec", "-i", container, "sh", "-c", command])
        }
        let quoted = "'" + command.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return (ssh, try arguments(for: "docker exec -i " + container + " sh -c " + quoted))
    }
    func arguments(for command: String) throws -> [String] {
        try validate()
        var args = [
            "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3", "-o", "ClearAllForwardings=yes", "-o", "RequestTTY=no", "-o",
            "StrictHostKeyChecking=yes", "-o", "ForwardAgent=no", "-o", "LogLevel=ERROR",
        ]
        if port > 0 { args += ["-p", String(port)] }
        if !identity.isEmpty { args += ["-i", (identity as NSString).expandingTildeInPath] }
        if !proxy.isEmpty { args += ["-J", proxy] }
        args += ["--", address, command]
        return args
    }
}

struct RemoteTemplate: Decodable {
    var agent: String, name: String, folder: String, binaries: [String]
}
struct RemoteBundle {
    let folder: URL
    var templates: [String: RemoteTemplate] {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("hooks.json")) else { return [:] }
        return (try? JSONDecoder().decode([String: RemoteTemplate].self, from: data)) ?? [:]
    }
    func configuration(_ host: RemoteHost, remove: Bool = false) throws -> Data {
        let manifest = folder.appendingPathComponent(host.observeOnly ? "observe.json" : "hooks.json")
        guard let table = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any],
            host.selected.allSatisfy({ table[$0] != nil }) || remove
        else { throw RemoteIssue(rt("接入模板不存在。", "No compatible templates.")) }
        let values: [String: Any] = [
            "templates": table, "selected": remove ? [String]() : host.selected, "codexHomes": host.codexHomes,
        ]
        return try JSONSerialization.data(withJSONObject: values)
    }
    static let platforms: Set<String> = [
        "darwin-arm64", "darwin-amd64", "linux-arm64", "linux-amd64", "freebsd-arm64", "freebsd-amd64",
    ]
    func binary(_ platform: String) throws -> URL {
        guard Self.platforms.contains(platform) else {
            throw RemoteIssue(rt("暂不支持此系统或架构。", "Unsupported OS or architecture."))
        }
        let path = folder.appendingPathComponent("island-remote-" + platform)
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw RemoteIssue(rt("此构建中缺少远端助手。", "Remote helper is missing from this build."))
        }
        return path
    }
    var probeCommand: String {
        let rules = templates.sorted(by: { $0.key < $1.key }).compactMap { id, item -> String? in
            let values = [id, item.folder] + item.binaries
            guard values.allSatisfy({ $0.range(of: #"^[a-zA-Z0-9_./-]+$"#, options: .regularExpression) != nil }) else {
                return nil
            }
            let checks =
                ["test -d \"$HOME/\(item.folder)\""] + item.binaries.map { "command -v '\($0)' >/dev/null 2>&1" }
            return "if " + checks.joined(separator: " || ") + "; then printf 'agent=\(id)\\n'; fi"
        }
        return
            ([
                "export PATH=\"$HOME/.local/bin:$HOME/.bun/bin:/usr/local/bin:/opt/homebrew/bin:$PATH\"",
                "printf 'island-os=%s\\nisland-cpu=%s\\n' \"$(uname -s)\" \"$(uname -m)\"",
            ] + rules).joined(separator: "\n")
    }
    func parseProbe(_ data: Data, host: RemoteHost) throws -> RemoteHost {
        var result = host
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
        func value(_ key: String) -> String {
            String(lines.first(where: { $0.hasPrefix(key) })?.dropFirst(key.count) ?? "").lowercased()
        }
        let arch = value("island-cpu=")
        let platform =
            value("island-os=") + "-"
            + (["x86_64", "amd64"].contains(arch)
                ? "amd64" : ["aarch64", "arm64"].contains(arch) ? "arm64" : "unknown")
        guard Self.platforms.contains(platform) else {
            throw RemoteIssue(rt("未识别到受支持的远端系统。", "Could not identify a supported remote platform."))
        }
        let table = templates
        result.platform = platform
        result.detected = Set(
            lines.filter { $0.hasPrefix("agent=") }.map { String($0.dropFirst(6)) }.filter { table[$0] != nil }
        ).sorted()
        if !host.configured && host.selected.isEmpty { result.selected = result.detected }
        return result
    }
    static var deploy: String {
        """
        set -eu
        umask 077
        d="$HOME/.island"
        [ ! -L "$d" ] && [ ! -L "$d/bin" ] && [ ! -L "$d/remote" ] || exit 48
        mkdir -p "$d/bin" "$d/remote"
        target="$d/bin/island-remote"
        if [ -e "$target" ] && [ ! -f "$d/remote/managed-v1" ]; then echo 'Existing unowned helper.' >&2; exit 48; fi
        f=$(mktemp "$d/bin/.remote.XXXXXX")
        trap 'rm -f "$f"' EXIT
        cat >"$f"
        chmod 700 "$f"
        "$f" version
        mv "$f" "$target"
        touch "$d/remote/managed-v1"
        """
    }
    static let uninstall = """
        set -eu
        d="$HOME/.island"
        [ ! -L "$d" ] && [ ! -L "$d/bin" ] && [ ! -L "$d/remote" ] || exit 48
        [ -f "$d/remote/managed-v1" ] || exit 48
        [ ! -e "$d/remote/state.json" ] || exit 48
        rm "$d/bin/island-remote" "$d/remote/managed-v1"
        """
    static let configure = #"exec "$HOME/.island/bin/island-remote" configure"#
    static func serve(peerID: UUID, usage: Bool = false) -> String {
        "exec \"$HOME/.island/bin/island-remote\" serve \(peerID.uuidString)" + (usage ? " --usage" : "")
    }
}
