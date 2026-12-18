import CryptoKit
import Darwin
import Foundation
import PlayCoverCore
import Security

public enum LumineEndpointKind: String, Codable, Sendable, CaseIterable {
    case local
    case remote
    case dev
}

public enum LumineTransport: Hashable, Codable, Sendable {
    case http(URL)
    case unixSocket(String)
}

public struct LumineEndpoint: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var displayName: String
    public var kind: LumineEndpointKind
    public var transport: LumineTransport
    public var allowInsecureLANHTTP: Bool
    public var modelName: String

    public init(
        id: String = UUID().uuidString,
        displayName: String,
        kind: LumineEndpointKind,
        transport: LumineTransport,
        allowInsecureLANHTTP: Bool = false,
        modelName: String = "lumine2"
    ) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.transport = transport
        self.allowInsecureLANHTTP = allowInsecureLANHTTP
        self.modelName = modelName
    }

    public var fingerprint: String {
        switch transport {
        case .unixSocket(let path):
            return "unix://\(path)"
        case .http(let url):
            let scheme = (url.scheme ?? "http").lowercased()
            let host = (url.host ?? "").lowercased()
            let port = url.port ?? (scheme == "https" ? 443 : 80)
            return "\(scheme)://\(host):\(port)"
        }
    }

    public var isRemoteNetworkEndpoint: Bool {
        switch transport {
        case .unixSocket:
            return false
        case .http(let url):
            guard let host = url.host else { return true }
            return !LumineEndpointSecurityPolicy.isLoopbackHost(host)
        }
    }
}

public enum LumineSecurityError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL
    case unsupportedScheme(String)
    case missingHost
    case insecureRemoteURL(String)
    case lanHTTPRequiresExplicitOptIn(String)
    case invalidSocketPath(String)
    case invalidBearerToken
    case privacyConsentRequired(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Lumine endpoint URL is invalid."
        case .unsupportedScheme(let scheme):
            return "Unsupported endpoint URL scheme '\(scheme)'; expected https or http."
        case .missingHost:
            return "Lumine HTTP endpoint URL is missing a host."
        case .insecureRemoteURL(let host):
            return "Public remote host '\(host)' requires https:// transport."
        case .lanHTTPRequiresExplicitOptIn(let host):
            return "Insecure HTTP to LAN host '\(host)' requires explicit user confirmation."
        case .invalidSocketPath(let path):
            return "Unix domain socket path is invalid or empty: '\(path)'."
        case .invalidBearerToken:
            return "Lumine bearer token contains invalid control characters."
        case .privacyConsentRequired(let endpoint):
            return "Remote screenshot upload consent is required before connecting to \(endpoint)."
        }
    }
}

public enum LumineEndpointSecurityPolicy {
    public static func validate(endpoint: LumineEndpoint) throws {
        switch endpoint.transport {
        case .unixSocket(let path):
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.contains("\0"),
                  !trimmed.contains("\0"),
                  !trimmed.isEmpty,
                  trimmed.utf8.count <= 103 else {
                throw LumineSecurityError.invalidSocketPath(path)
            }
        case .http(let url):
            guard let scheme = url.scheme?.lowercased() else {
                throw LumineSecurityError.invalidURL
            }
            guard scheme == "http" || scheme == "https" else {
                throw LumineSecurityError.unsupportedScheme(scheme)
            }
            guard let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !host.isEmpty else {
                throw LumineSecurityError.missingHost
            }
            if scheme == "https" {
                return
            }
            if isLoopbackHost(host) {
                return
            }
            if isPrivateLANIP(host) {
                if endpoint.allowInsecureLANHTTP {
                    return
                }
                throw LumineSecurityError.lanHTTPRequiresExplicitOptIn(host)
            }
            throw LumineSecurityError.insecureRemoteURL(host)
        }
    }

    public static func sanitizedBearerToken(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        guard !raw.contains("\r"), !raw.contains("\n"), !raw.contains("\0") else {
            throw LumineSecurityError.invalidBearerToken
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func isLoopbackHost(_ rawHost: String) -> Bool {
        HostIPClassifier.classify(rawHost, allowInetAton: false) == .loopback
    }

    public static func isPrivateLANIP(_ rawHost: String) -> Bool {
        switch HostIPClassifier.classify(rawHost, allowInetAton: false) {
        case .privateLAN, .linkLocal, .cgnat:
            return true
        default:
            return false
        }
    }
}

public protocol LumineSecretStoring: Sendable {
    func saveToken(_ token: String, forAccount account: String) throws
    func loadToken(forAccount account: String) throws -> String?
    func deleteToken(forAccount account: String) throws
}

public enum LumineKeychainError: Error, LocalizedError, Equatable, Sendable {
    case osStatus(OSStatus)
    case unexpectedItemData
    case invalidToken

    public var errorDescription: String? {
        switch self {
        case .osStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))."
        case .unexpectedItemData:
            return "Keychain item data could not be decoded as UTF-8."
        case .invalidToken:
            return "Bearer token contains invalid control characters."
        }
    }
}

public struct LumineKeychainStore: LumineSecretStoring, Sendable {
    public static let defaultService = "app.makedie.MacOver.lumine.endpoint"
    public let service: String

    public init(service: String = LumineKeychainStore.defaultService) {
        self.service = service
    }

    public func saveToken(_ token: String, forAccount account: String) throws {
        guard !token.contains("\r"), !token.contains("\n"), !token.contains("\0") else {
            throw LumineKeychainError.invalidToken
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try deleteToken(forAccount: account)
            return
        }
        let tokenData = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: tokenData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw LumineKeychainError.osStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = tokenData
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw LumineKeychainError.osStatus(addStatus)
        }
    }

    public func loadToken(forAccount account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw LumineKeychainError.osStatus(status)
        }
        guard let data = result as? Data,
              let string = String(data: data, encoding: .utf8) else {
            throw LumineKeychainError.unexpectedItemData
        }
        return string
    }

    public func deleteToken(forAccount account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw LumineKeychainError.osStatus(status)
    }
}

public final class InMemoryLumineSecretStore: LumineSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: String] = [:]

    public init() {}

    public func saveToken(_ token: String, forAccount account: String) throws {
        lock.withLock {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                tokens.removeValue(forKey: account)
            } else {
                tokens[account] = trimmed
            }
        }
    }

    public func loadToken(forAccount account: String) throws -> String? {
        lock.withLock { tokens[account] }
    }

    public func deleteToken(forAccount account: String) throws {
        _ = lock.withLock {
            tokens.removeValue(forKey: account)
        }
    }
}

public final class LuminePrivacyConsentStore: @unchecked Sendable {
    private static let defaultsKey = "lumine.consentedEndpointDigests.v1"
    private let userDefaults: UserDefaults
    private let lock = NSLock()

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public static func consentDigest(for endpoint: LumineEndpoint) -> String {
        let digest = SHA256.hash(data: Data(endpoint.fingerprint.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func requiresConsent(for endpoint: LumineEndpoint) -> Bool {
        endpoint.isRemoteNetworkEndpoint && !hasConsent(for: endpoint)
    }

    public func hasConsent(for endpoint: LumineEndpoint) -> Bool {
        guard endpoint.isRemoteNetworkEndpoint else { return true }
        let target = Self.consentDigest(for: endpoint)
        return lock.withLock {
            let stored = userDefaults.stringArray(forKey: Self.defaultsKey) ?? []
            return stored.contains(target)
        }
    }

    public func grantConsent(for endpoint: LumineEndpoint) {
        let target = Self.consentDigest(for: endpoint)
        lock.withLock {
            var stored = userDefaults.stringArray(forKey: Self.defaultsKey) ?? []
            if !stored.contains(target) {
                stored.append(target)
                userDefaults.set(stored, forKey: Self.defaultsKey)
            }
        }
    }

    public func revokeConsent(for endpoint: LumineEndpoint) {
        let target = Self.consentDigest(for: endpoint)
        lock.withLock {
            var stored = userDefaults.stringArray(forKey: Self.defaultsKey) ?? []
            stored.removeAll { $0 == target }
            userDefaults.set(stored, forKey: Self.defaultsKey)
        }
    }
}
