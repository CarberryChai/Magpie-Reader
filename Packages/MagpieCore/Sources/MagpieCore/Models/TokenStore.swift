import Foundation
import Security
import Synchronization

public protocol TokenStore: Sendable {
    func loadToken() throws -> String?
    func saveToken(_ token: String?) throws
}

public enum TokenStoreError: Error, LocalizedError, Sendable {
    case keychainStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .keychainStatus(let status):
            String(localized: "Keychain operation failed with status \(Int(status)).", bundle: .main)
        }
    }
}

public struct KeychainTokenStore: TokenStore {
    private let service: String
    private let account: String

    public init(service: String = "com.magpiereader.hf-token", account: String = "huggingface") {
        self.service = service
        self.account = account
    }

    public func loadToken() throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw TokenStoreError.keychainStatus(status)
        }
        guard let data = result as? Data else { return nil }
        let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (token?.isEmpty == false) ? token : nil
    }

    public func saveToken(_ token: String?) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = trimmed, !value.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                throw TokenStoreError.keychainStatus(status)
            }
            return
        }

        let data = Data(value.utf8)
        let updateAttributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw TokenStoreError.keychainStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw TokenStoreError.keychainStatus(addStatus)
        }
    }
}

public final class InMemoryTokenStore: TokenStore {
    private let storage = Mutex<String?>(nil)

    public init(initialToken: String? = nil) {
        storage.withLock { $0 = initialToken }
    }

    public func loadToken() throws -> String? {
        storage.withLock { $0 }
    }

    public func saveToken(_ token: String?) throws {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        storage.withLock { $0 = (trimmed?.isEmpty == false) ? trimmed : nil }
    }
}
