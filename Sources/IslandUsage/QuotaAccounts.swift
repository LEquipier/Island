import Darwin
import Foundation
import SQLite3

/// Resolved for the visible dashboard only. No addresses enter the quota ledger.
struct QuotaAccounts: Sendable {
    struct Login: Decodable, Sendable {
        var id: String?
        var email: String?
        var providerAccountId: String?
        var workspaceAccountId: String?
        var managedHomeRuntime: String?
    }
    struct Directory: Decodable {
        var accounts: [Login]
        var systemDefault: Login?
        var currentAccount: Login?
        var activeAccountId: String?
    }
    struct Response: Decodable { let result: Directory }
    struct Profile: Decodable {
        struct Entry: Decodable {
            var emailAddress: String?
            var organizationUuid: String?
        }
        let oauthAccount: Entry?
    }
    struct Route: Equatable, Sendable {
        let directory: URL
        let email: String
        let accountID: String
    }
    var codex: [String: Route] = [:]
    var addresses: [String: String] = [:]
    var cachedLogin: Set<String> = []

    static func email(_ string: String?) -> String? {
        guard let value = string?.trimmingCharacters(in: .whitespacesAndNewlines),
            value.utf8.count <= 254,
            value.range(of: #"^[^@\s\p{C}]+@[^@\s\p{C}]+\.[^@\s\p{C}]+$"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }

    static func codexRoutes(_ directory: Directory, home: URL) -> [String: Route] {
        var routes = [String: SetCandidate]()
        func add(_ login: Login, path: URL) {
            guard let email = email(login.email) else { return }
            for id in [login.providerAccountId, login.workspaceAccountId].compactMap({ $0 }) where !id.isEmpty {
                let label = "ID · " + localID(id, count: 4)
                let candidate = Route(directory: path, email: email, accountID: id)
                if let other = routes[label], other.route != candidate {
                    routes[label] = .ambiguous
                } else {
                    routes[label] = .one(candidate)
                }
            }
        }
        if let system = directory.systemDefault { add(system, path: home.appendingPathComponent(".codex")) }
        let folder = home.appendingPathComponent("Library/Application Support/orca/codex-accounts")
        for item in directory.accounts {
            guard let id = item.id, UUID(uuidString: id) != nil, item.managedHomeRuntime != "wsl" else { continue }
            add(item, path: folder.appendingPathComponent(id).appendingPathComponent("home"))
        }
        return routes.compactMapValues(\.route)
    }
    private enum SetCandidate {
        case one(Route)
        case ambiguous
        var route: Route? {
            if case .one(let value) = self { return value }
            return nil
        }
    }

    // Read the supported account listing only, without selecting or signing in.
    static func orca(_ provider: String, home: URL) -> Directory? {
        let cli = URL(fileURLWithPath: "/Applications/Orca.app/Contents/Resources/bin/orca")
        guard home.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.path,
            ["codex", "antigravity"].contains(provider), FileManager.default.isExecutableFile(atPath: cli.path)
        else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = cli
        process.arguments = ["account", "list", "--agent", provider, "--json"]
        process.currentDirectoryURL = home
        process.environment = [
            "HOME": home.path, "USER": NSUserName(), "TMPDIR": FileManager.default.temporaryDirectory.path,
            "PATH": "/usr/bin:/bin:/opt/homebrew/bin",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        do { try process.run() } catch { return nil }
        defer {
            if process.isRunning { process.terminate() }
            try? pipe.fileHandleForReading.close()
        }
        var bytes = Data()
        let fd = pipe.fileHandleForReading.fileDescriptor
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
            var info = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let status = poll(&info, 1, 100)
            if status == 0 || (status < 0 && errno == EINTR) { continue }
            guard status > 0 else { return nil }
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { return (try? JSONDecoder().decode(Response.self, from: bytes))?.result }
            guard bytes.count + chunk.count <= 512 * 1024 else { return nil }
            bytes.append(chunk)
        }
        return nil
    }

    static func resolve(home: URL, readings: [UsageReading], desktop: [UsageReading]) -> Self {
        var result = Self()
        guard home.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.path else {
            return result
        }
        if readings.contains(where: { $0.provider == "codex" }), let listing = orca("codex", home: home) {
            result.codex = codexRoutes(listing, home: home)
        }
        let agy = readings.contains(where: { $0.provider == "agy" }) ? orca("antigravity", home: home) : nil
        for item in readings {
            switch item.provider {
            case "codex": result.addresses[item.id] = result.codex[item.account]?.email
            case "agy":
                if let agy { result.addresses[item.id] = agyEmail(item, desktop: desktop, listing: agy) }
            case "claude":
                guard
                    let match = desktop.first(where: {
                        $0.id == item.id && abs($0.updatedAt.timeIntervalSince(item.updatedAt)) < 1
                    }),
                    let ref = match.desktopReference
                else { continue }
                let file = home.appendingPathComponent(".claude.json")
                guard let attr = try? FileManager.default.attributesOfItem(atPath: file.path),
                    attr[.type] as? FileAttributeType == .typeRegular,
                    (attr[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                    (attr[.size] as? NSNumber)?.intValue ?? Int.max < 8 * 1024 * 1024,
                    let data = try? Data(contentsOf: file),
                    let profile = (try? JSONDecoder().decode(Profile.self, from: data))?.oauthAccount,
                    let org = profile.organizationUuid, localID(org) == ref
                else { continue }
                result.addresses[item.id] = email(profile.emailAddress)
                result.cachedLogin.insert(item.id)
            case "cursor":
                if item.desktopReference == localID("default"),
                    let address = cursorLogin(home: home, observed: item.earliestObservation)
                {
                    result.addresses[item.id] = address
                    result.cachedLogin.insert(item.id)
                }
            default: break
            }
        }
        return result
    }

    static func agyEmail(_ reading: UsageReading, desktop: [UsageReading], listing: Directory) -> String? {
        let matches = desktop.filter { candidate in
            guard candidate.provider == "agy", candidate.desktopReference != nil else { return false }
            if reading.origin == "orca" { return candidate.desktopReference == reading.desktopReference }
            guard reading.origin == "agy-cli" else { return false }
            // Anonymous CLI snapshots must match the active identity and at least
            // two independently timestamped windows of that exact profile.
            let matching = reading.windows.compactMap { w -> Date? in
                guard let reset = w.resetsAt,
                    candidate.windows.contains(where: {
                        $0.label == w.label && $0.resetsAt.map { abs($0.timeIntervalSince(reset)) < 2 } == true
                    })
                else { return nil }
                return reset
            }
            return Set(matching).count >= 2
        }
        guard matches.count == 1, let ref = matches[0].desktopReference else { return nil }
        let people = listing.accounts.filter { $0.id.map { localID($0) == ref } == true }
        guard people.count == 1, let address = email(people[0].email) else { return nil }
        if reading.origin == "agy-cli" {
            guard listing.activeAccountId == people[0].id,
                listing.currentAccount?.email?.lowercased() == address.lowercased()
            else { return nil }
        }
        return address
    }

    private static func cursorLogin(home: URL, observed: Date) -> String? {
        let path = home.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        guard path.resolvingSymlinksInPath().path == path.path,
            let attr = try? FileManager.default.attributesOfItem(atPath: path.path),
            attr[.type] as? FileAttributeType == .typeRegular,
            (attr[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
            let updated = attr[.modificationDate] as? Date, updated <= observed
        else { return nil }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard
            sqlite3_prepare_v2(
                db, "SELECT value FROM ItemTable WHERE key='cursorAuth/cachedEmail' LIMIT 1", -1, &statement, nil)
                == SQLITE_OK,
            sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_bytes(statement, 0) <= 254,
            let ptr = sqlite3_column_text(statement, 0)
        else { return nil }
        return email(String(cString: ptr))
    }
}
