import Foundation
import Security
import CFNetwork

/// Own application secrets only. No CLI tokens or system login records are enumerated.
struct UsageVault: Sendable {
    private let service: String
    init(root: URL) {
        service = "Island.Usage." + localID(root.standardizedFileURL.path)
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    func save(_ bytes: Data, for account: String) throws {
        let selection = query(account)
        let attributes: [String: Any] = [kSecValueData as String: bytes,
                                          kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(selection as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw UsageFailure.auth }
        let add = selection.merging(attributes) { _, new in new }
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw UsageFailure.auth }
    }

    func get(_ account: String) throws -> Data {
        guard let data = try existing(account) else { throw UsageFailure.auth }
        return data
    }

    func existing(_ account: String) throws -> Data? {
        var selection = query(account)
        selection[kSecMatchLimit as String] = kSecMatchLimitOne
        selection[kSecReturnData as String] = true
        var output: CFTypeRef?
        let status = SecItemCopyMatching(selection as CFDictionary, &output)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = output as? Data else {
            throw UsageFailure.auth
        }
        return data
    }

    func remove(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound { throw UsageFailure.auth }
    }
}

final class UsageTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = UsageTransport()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // A custom endpoint must never redirect authorization or device keys elsewhere.
        completionHandler(nil)
    }

    static func base(_ address: String, acceptsLoopback: Bool, acceptsBasic: Bool = false) throws -> (url: URL, auth: String?) {
        guard var parts = URLComponents(string: address),
              let host = parts.host?.lowercased(), !host.isEmpty, parts.fragment == nil, parts.query == nil,
              parts.scheme?.lowercased() == "https" || (acceptsLoopback && ["localhost", "127.0.0.1"].contains(host) && parts.scheme?.lowercased() == "http") else {
            throw UsageFailure.invalid
        }
        var auth: String?
        if parts.user != nil || parts.password != nil {
            guard acceptsBasic, let user = parts.user, !user.isEmpty, let password = parts.password else { throw UsageFailure.invalid }
            auth = "Basic " + Data((user + ":" + password).utf8).base64EncodedString()
            parts.user = nil
            parts.password = nil
        }
        guard let url = parts.url else { throw UsageFailure.invalid }
        return (url, auth)
    }

    static func configuration(for request: URLRequest) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        // User-supplied loopback bearer tokens must stay on this Mac.
        if request.url?.host == "127.0.0.1" {
            config.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: false,
                kCFNetworkProxiesHTTPSEnable as String: false,
                kCFNetworkProxiesSOCKSEnable as String: false,
                kCFNetworkProxiesProxyAutoConfigEnable as String: false,
                kCFNetworkProxiesProxyAutoDiscoveryEnable as String: false
            ]
        }
        return config
    }

    func fetch(_ request: URLRequest, limit: Int = 1_048_576) async throws -> (bytes: Data, status: Int) {
        let session = URLSession(configuration: Self.configuration(for:request), delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, raw) = try await session.bytes(for: request)
        guard let response = raw as? HTTPURLResponse, response.expectedContentLength <= limit else { throw UsageFailure.invalid }
        var result = Data()
        if response.expectedContentLength > 0 { result.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in bytes {
            guard result.count < limit else { throw UsageFailure.invalid }
            result.append(byte)
        }
        return (result, response.statusCode)
    }

    func json(_ request: URLRequest) async throws -> [String: Any] {
        let result: (bytes: Data, status: Int)
        do {
            result = try await fetch(request)
        } catch let error as UsageFailure { throw error }
        catch { throw UsageFailure.network }
        switch result.status {
        case 200..<300: break
        case 401, 403: throw UsageFailure.auth
        case 429: throw UsageFailure.rateLimited
        case 500..<600: throw UsageFailure.server
        default: throw UsageFailure.invalid
        }
        guard let object = try? JSONSerialization.jsonObject(with: result.bytes) as? [String: Any] else { throw UsageFailure.invalid }
        return object
    }
}
