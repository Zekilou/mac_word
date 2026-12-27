import Foundation
import Security
import WordRecitingCore

/// 机密存储抽象：API Key 等敏感值不应落在 UserDefaults（明文 plist）。
/// @ai: 生产用 Keychain（`KeychainSecretStore`）；测试注入 `InMemorySecretStore`，
///      避免单元测试污染真实钥匙串，也避免依赖签名/授权环境。
enum SecretReadResult: Equatable, Sendable {
    case found(String), missing, unavailable
    var value: String? { if case .found(let value) = self { return value }; return nil }
    var isAvailable: Bool { self != .unavailable }
}

protocol SecretStore: Sendable {
    /// 读取机密；不存在返回 nil。
    func readSecret(for key: String) -> SecretReadResult
    /// 写入机密；value 为 nil 表示删除。
    @discardableResult
    func setSecret(_ value: String?, for key: String) -> Bool
}

extension SecretStore {
    func secret(for key: String) -> String? { readSecret(for: key).value }
}

/// 进程内机密存储（测试用；不落盘）。
final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    init() {}

    func readSecret(for key: String) -> SecretReadResult {
        lock.lock(); defer { lock.unlock() }
        return storage[key].map(SecretReadResult.found) ?? .missing
    }

    @discardableResult
    func setSecret(_ value: String?, for key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let value, !value.isEmpty {
            storage[key] = value
        } else {
            storage.removeValue(forKey: key)
        }
        return true
    }

    /// 按标识复用同一实例：同一个 UserDefaults suite 对应的多个 AppSettings 必须共享
    /// 同一个机密存储，否则「写设置 → 新建实例 → 读设置」的持久化语义在测试下会失效。
    /// @ai: 测试清理时调 `resetRegistry()`（或让其随进程结束自然回收）。
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: InMemorySecretStore] = [:]

    static func shared(identifier: String) -> InMemorySecretStore {
        registryLock.lock(); defer { registryLock.unlock() }
        if let existing = registry[identifier] { return existing }
        let store = InMemorySecretStore()
        registry[identifier] = store
        return store
    }

    /// 清空注册表（测试 tearDown 用，避免跨用例串味）。
    static func resetRegistry() {
        registryLock.lock(); defer { registryLock.unlock() }
        registry.removeAll()
    }
}

/// Keychain 机密存储（生产用）。
/// @ai: 用 kSecClassGenericPassword，service = bundle id（未打包时退回品牌名）。
///      写入/删除明确返回系统操作是否成功。不能因 Keychain 失败而写入明文 defaults。
///      可访问性沿用 kSecAttrAccessibleAfterFirstUnlock；未启用 synchronizable。
final class KeychainSecretStore: SecretStore, @unchecked Sendable {
    static let shared = KeychainSecretStore()

    private let service: String

    init(service: String = Bundle.main.bundleIdentifier ?? AppIdentity.supportDirName) {
        self.service = service
    }

    private func query(for key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    func readSecret(for key: String) -> SecretReadResult {
        var q = query(for: key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else { return .unavailable }
        return .found(text)
    }

    @discardableResult
    func setSecret(_ value: String?, for key: String) -> Bool {
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(query(for: key) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        // 先尝试更新，不存在再新增（避免 errSecDuplicateItem）
        let updateStatus = SecItemUpdate(query(for: key) as CFDictionary,
                                         attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var add = query(for: key)
            add.merge(attributes) { _, new in new }
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return updateStatus == errSecSuccess
    }
}
