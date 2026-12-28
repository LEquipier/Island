import Foundation
import Darwin
import IslandCore

/// Input is intentionally whitelisted. Never spool the sender's complete JSON, hooks or status-line input.
public enum UsageBridge {
    public static func handle(arguments: [String], stdin: Data, root: URL = IslandPaths.root) -> (output: String, status: Int32) {
        var args = arguments
        if args.first == "usage" { args.removeFirst() }
        if args == ["claude-statusline"] {
            if stdin.count <= 1_048_576, let object = try? JSONSerialization.jsonObject(with: stdin) as? [String: Any],
               let reading = ProviderDecoder.claude(object, account: "", now: Date()) {
                try? UsageFiles(root).post(.init(source: "claude", reading: reading))
            }
            return ("", 0)
        }
        let help = "island usage push --source custom.<id> [--validate] < reading.json\n"
        if args.isEmpty || args == ["--help"] || args == ["push", "--help"] { return (help, 0) }
        guard args.first == "push" else { return (help, 2) }
        args.removeFirst()
        var source: String?
        var validate = false
        while !args.isEmpty {
            let arg = args.removeFirst()
            if arg == "--source", source == nil, !args.isEmpty { source = args.removeFirst() }
            else if arg == "--validate", !validate { validate = true }
            else { return receipt("invalid_arguments", success: false) }
        }
        guard let source, source.range(of: #"^custom\.[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}\z"#, options: .regularExpression) != nil else {
            return receipt("unregistered", success: false)
        }
        do {
            let envelope = try UsagePayload.parse(stdin, source: source)
            if validate { return receipt("validated", success: true) }
            let storage = UsageFiles(root)
            guard storage.isRunning, let manifest = storage.load(UsageManifest.self, "manifest.json") else {
                return receipt("unavailable", success: false)
            }
            guard let enabled = manifest.allowed[source] else { return receipt("unregistered", success: false) }
            guard enabled else { return receipt("disabled", success: false) }
            try storage.post(envelope)
            return receipt("accepted", success: true)
        } catch let detail as UsageInputError {
            return receipt(detail.rawValue, success: false)
        } catch {
            return receipt("unavailable", success: false)
        }
    }

    private static func receipt(_ result: String, success: Bool) -> (String, Int32) {
        ("{\"valid\":\(success),\"result\":\"\(result)\"}\n", success ? 0 : 1)
    }
}

enum UsageInputError: String, Error {
    case malformed = "invalid_data"
    case tooLarge = "too_large"
    case window = "invalid_window"
    case amount = "invalid_amount"
    case invalidLifetime = "invalid_ttl"
}

enum UsageFailure: String, Error, Codable {
    case auth, network, rateLimited = "rate_limited", invalid = "invalid_response", server, unknown
    var description: String {
        switch self {
        case .auth: return uText("认证失败，请检查连接信息。", "Authentication failed. Check your connection settings.")
        case .network: return uText("连接失败", "Connection failed")
        case .rateLimited: return uText("请求过于频繁，请稍后再试。", "Too many requests. Try again later.")
        case .invalid: return uText("无法识别读数", "Invalid reading")
        case .server: return uText("服务暂时不可用", "Service unavailable")
        case .unknown: return uText("来源暂不可用", "Source unavailable")
        }
    }
}

struct UsageEnvelope: Codable {
    let source: String
    var reading: UsageReading? = nil
    var failure: UsageFailure? = nil
    var timestamp: Date = Date()
}

struct UsageManifest: Codable {
    var allowed: [String: Bool]
}

struct UsageFiles {
    let directory: URL
    var inbox: URL { directory.appendingPathComponent("inbox", isDirectory: true) }
    init(_ root: URL) {
        self.directory = root.appendingPathComponent("usage", isDirectory: true)
    }

    func prepare() throws {
        try Self.makePrivate(directory)
        try Self.makePrivate(inbox)
    }

    static func makePrivate(_ folder: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let info = try fm.attributesOfItem(atPath: folder.path)
        guard info[.type] as? FileAttributeType == .typeDirectory,
              (info[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { throw CocoaError(.fileNoSuchFile) }
        if (info[.posixPermissions] as? NSNumber)?.intValue != 0o700 {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
    }

    func write<T: Encodable>(_ value: T, _ file: String) throws {
        let path = directory.appendingPathComponent(file)
        try JSONEncoder().encode(value).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    func load<T: Decodable>(_ type: T.Type, _ file: String) -> T? {
        let path = directory.appendingPathComponent(file)
        guard let info = try? FileManager.default.attributesOfItem(atPath: path.path),
              info[.type] as? FileAttributeType == .typeRegular,
              (info[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (info[.size] as? NSNumber)?.intValue ?? Int.max <= 16_777_216,
              let bytes = try? Data(contentsOf: path) else { return nil }
        return try? JSONDecoder().decode(T.self, from: bytes)
    }

    func takeLock(create: Bool) -> Int32? {
        let lock = directory.appendingPathComponent("running.lock")
        let fd = open(lock.path, O_CLOEXEC | O_NOFOLLOW | O_RDWR | (create ? O_CREAT : 0), 0o600)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
        close(fd)
        return nil
    }

    var isRunning: Bool {
        let lock = directory.appendingPathComponent("running.lock")
        let fd = open(lock.path, O_CLOEXEC | O_NOFOLLOW | O_RDWR)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    func post(_ value: UsageEnvelope) throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: inbox.path)
        guard files.count < 256 else { throw UsageFailure.rateLimited }
        try write(value, "inbox/\(UUID().uuidString).json")
    }

    func drain() -> [UsageEnvelope] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: inbox.path)) ?? []
        var envelopes: [UsageEnvelope] = []
        for file in files.prefix(256) where file.hasSuffix(".json") && UUID(uuidString: String(file.dropLast(5))) != nil {
            let url = inbox.appendingPathComponent(file)
            if let item = load(UsageEnvelope.self, "inbox/" + file) {
                envelopes.append(item)
            }
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { try? fm.removeItem(at: url) }
        }
        return envelopes.sorted { $0.timestamp < $1.timestamp }
    }
}

enum UsagePayload {
    typealias Object = [String: Any]
    private static let allowedCurrencies = Set(Locale.Currency.isoCurrencies.map(\.identifier))
    private static let decimalPattern = #"^-?(?:0|[1-9][0-9]{0,28})(?:\.[0-9]{1,8})?\z"#

    static func parse(_ data: Data, source: String, now: Date = Date()) throws -> UsageEnvelope {
        guard data.count <= 16_384 else { throw UsageInputError.tooLarge }
        guard String(data: data, encoding: .utf8) != nil, !data.contains(0),
              let object = try? JSONSerialization.jsonObject(with: data) as? Object else { throw UsageInputError.malformed }
        try validateStructure(data)
        if let error = object["error"] as? Object {
            guard object.count == 1, error.count == 1, let text = error["kind"] as? String,
                  let kind = UsageFailure(rawValue: text) else { throw UsageInputError.malformed }
            return UsageEnvelope(source: source, failure: kind, timestamp: now)
        }
        guard keys(object, ["account", "plan", "windows", "balances", "ttl_seconds"]) else { throw UsageInputError.malformed }
        let account = try text(object["account"], max: 128)
        let plan = try text(object["plan"], max: 64)
        var windows: [UsageWindow] = []
        if let raw = object["windows"] {
            guard let list = raw as? [Object], list.count <= 8 else { throw UsageInputError.window }
            for item in list {
                guard keys(item, ["label", "used_percent", "resets_at", "amount"]),
                      let label = try? text(item["label"], max: 32), !label.isEmpty,
                      let percent = number(item["used_percent"]), (0...100).contains(percent) else { throw UsageInputError.window }
                var reset: Date?
                if let value = item["resets_at"] {
                    guard let raw = value as? String, let date = Dates.iso8601(raw) else { throw UsageInputError.window }
                    reset = date
                }
                let amount = try item["amount"].map { try amountValue($0, isWallet: false) }
                windows.append(.init(label: label, usedPercent: percent, resetsAt: reset, amount: amount))
            }
        }
        var balances: [UsageAmount] = []
        if let raw = object["balances"] {
            guard let list = raw as? [Object], list.count <= 4 else { throw UsageInputError.amount }
            balances = try list.map { try amountValue($0, isWallet: true) }
        }
        guard !windows.isEmpty || !balances.isEmpty else { throw UsageInputError.malformed }
        var ttl: Double = 1800
        if let value = object["ttl_seconds"] {
            guard let seconds = number(value), (300...86400).contains(seconds), seconds.rounded() == seconds,
                  let n = value as? NSNumber, !["d", "f"].contains(String(cString: n.objCType)) else { throw UsageInputError.invalidLifetime }
            ttl = seconds
        }
        let value = UsageReading(provider: source, account: account, plan: plan, windows: windows, balances: balances,
                                 updatedAt: now, validUntil: now.addingTimeInterval(ttl))
        return UsageEnvelope(source: source, reading: value, timestamp: now)
    }

    private static func keys(_ object: Object, _ names: Set<String>) -> Bool { names.isSuperset(of: object.keys) }

    private static func number(_ input: Any?) -> Double? {
        guard let n = input as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    private static func text(_ input: Any?, max: Int) throws -> String {
        guard let input else { return "" }
        guard let value = input as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.unicodeScalars.count <= max, value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw UsageInputError.malformed
        }
        return value
    }

    private static func decimal(_ value: Any?) throws -> Decimal {
        guard let string = value as? String, string.range(of: decimalPattern, options: .regularExpression) != nil,
              let value = Decimal(string: string, locale: Locale(identifier: "en_US_POSIX")) else { throw UsageInputError.amount }
        return value
    }

    private static func amountValue(_ item: Any, isWallet: Bool) throws -> UsageAmount {
        let key = isWallet ? "value" : "used"
        guard let object = item as? Object, keys(object, [key, "limit", "currency", "unit"]),
              (object["currency"] != nil) != (object["unit"] != nil) else { throw UsageInputError.amount }
        var unit: String
        if let currency = object["currency"] as? String, allowedCurrencies.contains(currency) {
            unit = currency
        } else if let label = try? text(object["unit"], max: 24), !label.isEmpty {
            unit = label
        } else { throw UsageInputError.amount }
        let value = try decimal(object[key])
        let limit = try object["limit"].map { try decimal($0) }
        guard (isWallet || (limit != nil && value >= 0)), limit.map({ $0 >= 0 }) ?? true else { throw UsageInputError.amount }
        return .init(value: value, limit: limit, unit: unit, isCurrency: object["currency"] != nil)
    }

    // JSONSerialization silently collapses duplicate keys. Inspect its already valid input
    // once more, decoding each key to catch escape aliases such as "a" and "\u0061".
    private static func validateStructure(_ data: Data) throws {
        let bytes = [UInt8](data)
        var keys: [Set<String>] = []
        var index = 0
        func skipSpaces(_ offset: Int) -> Int {
            var j = offset
            while j < bytes.count, [32, 9, 10, 13].contains(bytes[j]) { j += 1 }
            return j
        }
        while index < bytes.count {
            switch bytes[index] {
            case 123:
                keys.append([])
                if keys.count > 8 { throw UsageInputError.malformed }
            case 125: _ = keys.popLast()
            case 44:
                let next = skipSpaces(index + 1)
                if next < bytes.count, [125, 93].contains(bytes[next]) { throw UsageInputError.malformed }
            case 110: throw UsageInputError.malformed // null
            case 34:
                let start = index
                index += 1
                while index < bytes.count, bytes[index] != 34 {
                    if bytes[index] == 92 { index += 1 }
                    index += 1
                }
                let next = skipSpaces(index + 1)
                if next < bytes.count, bytes[next] == 58 {
                    guard !keys.isEmpty, let name = try? JSONDecoder().decode(String.self, from: Data(bytes[start...index])),
                          keys[keys.count - 1].insert(name).inserted else { throw UsageInputError.malformed }
                }
            default: break
            }
            index += 1
        }
    }
}

enum Dates {
    static func iso8601(_ string: String) -> Date? {
        guard string.count <= 48 else { return nil }
        return (try? Date(string, strategy: .iso8601)) ?? (try? Date(string, strategy: .iso8601.time(includingFractionalSeconds: true)))
    }

    static func decode(_ value: Any?) -> Date? {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let seconds = n.doubleValue > 1e11 ? n.doubleValue / 1000 : n.doubleValue
            guard seconds.isFinite, seconds > 0, seconds <= 253402300799 else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
        if let string = value as? String { return iso8601(string) ?? Double(string).flatMap { decode(NSNumber(value: $0)) } }
        return nil
    }
}
