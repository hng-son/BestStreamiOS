import Foundation
import Security

final class LocalStorage {
    static let shared = LocalStorage()

    private let defaults = UserDefaults.standard
    private let keychainService = "com.cloudphone.ios.accounts"
    private let keychainAccount = "saved_accounts_v1"

    private enum Key {
        static let devicesCache = "cp_devices_cache_v1"
        static let customDevices = "cp_custom_devices_v1"
        static let lockedKeys = "cp_locked_keys_v1"
        static let uiPrefs = "cp_ui_prefs_v1"
    }

    func loadAccounts() -> [CloudAccount] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
           let data = out as? Data,
           let decoded = try? JSONDecoder().decode([CloudAccount].self, from: data) {
            return decoded
        }
        return []
    }

    func saveAccounts(_ accounts: [CloudAccount]) {
        guard let data = try? JSONEncoder().encode(accounts) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    func loadDevicesCache() -> [CloudDevice] {
        guard let data = defaults.data(forKey: Key.devicesCache),
              let list = try? JSONDecoder().decode([CloudDevice].self, from: data) else {
            return []
        }
        return list
    }

    func saveDevicesCache(_ devices: [CloudDevice]) {
        if let data = try? JSONEncoder().encode(devices) {
            defaults.set(data, forKey: Key.devicesCache)
        }
    }

    func loadCustomDevices() -> [CloudDevice] {
        guard let data = defaults.data(forKey: Key.customDevices),
              let list = try? JSONDecoder().decode([CloudDevice].self, from: data) else {
            return []
        }
        return list
    }

    func saveCustomDevices(_ devices: [CloudDevice]) {
        if let data = try? JSONEncoder().encode(devices) {
            defaults.set(data, forKey: Key.customDevices)
        }
    }

    func loadLockedKeys() -> Set<String> {
        let arr = defaults.stringArray(forKey: Key.lockedKeys) ?? []
        return Set(arr)
    }

    func saveLockedKeys(_ keys: Set<String>) {
        defaults.set(Array(keys), forKey: Key.lockedKeys)
    }

    func loadUiPrefs() -> UiPrefs {
        guard let data = defaults.data(forKey: Key.uiPrefs),
              let prefs = try? JSONDecoder().decode(UiPrefs.self, from: data) else {
            return UiPrefs()
        }
        return prefs
    }

    func saveUiPrefs(_ prefs: UiPrefs) {
        if let data = try? JSONEncoder().encode(prefs) {
            defaults.set(data, forKey: Key.uiPrefs)
        }
    }
}
