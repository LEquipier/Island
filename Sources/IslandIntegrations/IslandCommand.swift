import Darwin
import Foundation
import IslandCore

public enum IslandCommand {
    public struct Result: Sendable {
        public let output: String
        public let status: Int32
        public let error: String
        init(_ output: String = "", status: Int32 = 0, error: String = "") {
            self.output = output
            self.status = status
            self.error = error
        }
    }

    public static func run(arguments: [String], stdin: Data,
                           home: URL = FileManager.default.homeDirectoryForCurrentUser,
                           root: URL? = nil, helperURL: URL? = nil,
                           environment: [String:String] = ProcessInfo.processInfo.environment) -> Result {
        let paths = IntegrationPaths(home: home, root: root)
        if arguments.contains("--help") || arguments == ["help"] || arguments == ["-h"] {
            return Result(help + "\n")
        }
        if arguments.first == "hooks" { return configure(arguments,paths:paths,helperURL:helperURL) }
        if arguments == ["--version"] { return Result("island 1.2.3\n") }
        let validate = arguments.contains("--validate") || arguments.first == "validate"
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1),
                  !arguments[index + 1].hasPrefix("--") else { return nil }
            return arguments[index + 1]
        }
        guard let source = value("--source"), HookManifest.validSource(source) else {
            return Result(status: 1, error: "Use --source <agent>. See island --help.")
        }
        let event = value("--event")
        if validate {
            let report = HookPayload.validate(stdin, source: source, eventName: event, root: paths.root)
            return Result(IntegrationFiles.text(report, pretty: true) + "\n", status: report["ok"] as? Bool == true ? 0 : 1)
        }
        let log = BridgeLog(paths: paths, source: source)
        do {
            let payload = try HookPayload.parse(stdin, source: source, eventName: event, root: paths.root, environment: environment)
            // A confirmed follow-up already owns the host control stream.
            // Let native checks continue and avoid a second card for this turn.
            if let attached = environment["ISLAND_FOLLOWUP"], let first = payload.events.first,
               ["claude","codex"].contains(source), first.key == attached {
                return Result("{}\n")
            }
            let interactive = payload.interactive && !arguments.contains("--observe-only")
            let seconds = value("--timeout").flatMap(Int.init) ?? 7100
            let client = IslandBridgeClient(home: home, root: paths.root)
            let kind = HookPayload.knownEvent(payload.eventName) ? payload.eventName : "custom"
            do {
                var outgoing = payload.events
                if payload.interactive && !interactive {
                    outgoing[0].metadata["jumpOnly"] = "true"
                    outgoing[0].metadata.removeValue(forKey: "allowSession")
                }
                let reply = try client.exchange(outgoing, interactive: interactive, timeout: seconds)
                if let first = outgoing.first { GhosttyTitle.apply(first,paths:paths,environment:environment) }
                log.record("event=" + kind)
                return Result((interactive ? payload.output(for: reply) : payload.defaultOutput) + "\n")
            } catch {
                log.record("event=" + kind + " connect failed or expired")
                return Result(payload.defaultOutput + "\n")
            }
        } catch {
            log.record("invalid JSON or event")
            return Result("{}\n")
        }
    }

    static let help = """
    Island · macOS agent bridge
      island --source <agent> [--event <name>] [--observe-only] [--timeout <seconds>]
      island --validate --source <agent> [--event <name>]
      island hooks list [--json]
      island hooks prepare
      island hooks install <id> [--observe-only]
      island hooks install dsh --profile desktop|headless|acp|dsh-tui
      island hooks repair|remove|forget <id>
      island hooks add <agent> <absolute-directory>
      island hooks remove-all --yes
      island hooks templates [--observe-only]
      island ssh list | <host UUID or alias>
      island usage push
      island usage claude-statusline

    Send one JSON object on stdin. Use --validate for an offline schema check.
    Hooks default to no decision if the app is offline. Only a live, supported
    interactive event can receive a user answer. ISLAND_HOME selects a profile.
    """
}

private struct BridgeLog {
    let paths: IntegrationPaths
    let source: String

    func record(_ message: String) {
        let folder = paths.root.appendingPathComponent("logs")
        let file = folder.appendingPathComponent("bridge.log")
        // Best effort only. Rotation and append never expose the raw payload.
        do {
            try IntegrationFiles.ownedDirectory(paths.root)
            try IntegrationFiles.ownedDirectory(folder, requirePrivate: true)
            let fd = open(file.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_APPEND | O_CREAT, 0o600)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
                  info.st_mode & 0o077 == 0, info.st_nlink == 1, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
            if info.st_size > 524288 { guard ftruncate(fd, 0) == 0 else { return } }
            var data = try IntegrationFiles.json(["t": ISO8601DateFormatter().string(from: Date()), "s":source, "m":message])
            data.append(10)
            try FileHandle(fileDescriptor:fd, closeOnDealloc:false).write(contentsOf: data)
        } catch { return }
    }
}
